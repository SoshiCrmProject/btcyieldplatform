// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";

/**
 * @title InsuranceFund
 * @notice Manages insurance fund for covering losses and compensating users
 * @dev Holds funds to protect users against smart contract risks
 */
contract InsuranceFund is AccessControl, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    // Role definitions
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");
    bytes32 public constant CLAIMS_ASSESSOR_ROLE = keccak256("CLAIMS_ASSESSOR_ROLE");
    bytes32 public constant VAULT_ROLE = keccak256("VAULT_ROLE");

    // Constants
    uint256 private constant BASIS_POINTS = 10000;
    uint256 private constant MAX_PAYOUT_BPS = 2000; // Max 20% of fund per claim
    uint256 private constant CLAIM_PERIOD = 30 days;
    uint256 private constant VOTING_PERIOD = 7 days;

    // State variables
    IERC20 public immutable btcToken;
    address public stakingVault;
    uint256 public totalFunds;
    uint256 public totalPaidOut;
    uint256 public claimNonce;
    uint256 public minClaimAmount;
    uint256 public maxClaimAmount;

    // Claim structures
    enum ClaimStatus { Pending, Approved, Rejected, Paid, Expired }
    
    struct Claim {
        uint256 id;
        address claimant;
        uint256 amount;
        uint256 lossAmount;
        string reason;
        bytes32 evidenceHash;
        uint256 timestamp;
        uint256 approvalDeadline;
        ClaimStatus status;
        uint256 approvals;
        uint256 rejections;
        mapping(address => bool) hasVoted;
    }

    struct InsuranceMetrics {
        uint256 totalClaims;
        uint256 approvedClaims;
        uint256 rejectedClaims;
        uint256 totalClaimAmount;
        uint256 coverageRatio;
        uint256 lastUpdateTime;
    }

    // Mappings
    mapping(uint256 => Claim) public claims;
    mapping(address => uint256[]) public userClaims;
    mapping(address => uint256) public userPayouts;
    InsuranceMetrics public metrics;

    // Events
    event FundsDeposited(address indexed depositor, uint256 amount);
    event ClaimSubmitted(uint256 indexed claimId, address indexed claimant, uint256 amount);
    event ClaimVoted(uint256 indexed claimId, address indexed voter, bool approved);
    event ClaimApproved(uint256 indexed claimId, uint256 payoutAmount);
    event ClaimRejected(uint256 indexed claimId, string reason);
    event ClaimPaid(uint256 indexed claimId, address indexed claimant, uint256 amount);
    event EmergencyWithdraw(address indexed recipient, uint256 amount);
    event ParametersUpdated(uint256 minClaim, uint256 maxClaim);
    event VaultUpdated(address indexed newVault);

    // Errors
    error InvalidAmount();
    error InvalidClaim();
    error ClaimNotFound();
    error AlreadyVoted();
    error VotingClosed();
    error ClaimNotApproved();
    error InsufficientFunds();
    error PayoutTooLarge();
    error ClaimExpired();
    error Unauthorized();

    /**
     * @notice Initialize the insurance fund
     * @param _btcToken Address of the BTC token
     * @param _stakingVault Address of the staking vault
     */
    constructor(address _btcToken, address _stakingVault) {
        if (_btcToken == address(0) || _stakingVault == address(0)) revert InvalidAmount();

        btcToken = IERC20(_btcToken);
        stakingVault = _stakingVault;
        
        minClaimAmount = 0.1 * 10**8; // 0.1 BTC minimum
        maxClaimAmount = 100 * 10**8; // 100 BTC maximum

        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);
        _grantRole(GUARDIAN_ROLE, msg.sender);
        _grantRole(CLAIMS_ASSESSOR_ROLE, msg.sender);
        _grantRole(VAULT_ROLE, _stakingVault);
    }

    /**
     * @notice Deposit funds to insurance fund
     * @param amount Amount to deposit
     */
    function deposit(uint256 amount) external nonReentrant {
        if (amount == 0) revert InvalidAmount();

        btcToken.safeTransferFrom(msg.sender, address(this), amount);
        totalFunds += amount;

        emit FundsDeposited(msg.sender, amount);
    }

    /**
     * @notice Submit an insurance claim
     * @param lossAmount Amount of loss incurred
     * @param requestedAmount Amount requested as compensation
     * @param reason Reason for the claim
     * @param evidenceHash IPFS hash of evidence documents
     * @return claimId The ID of the submitted claim
     */
    function submitClaim(
        uint256 lossAmount,
        uint256 requestedAmount,
        string calldata reason,
        bytes32 evidenceHash
    ) external nonReentrant whenNotPaused returns (uint256 claimId) {
        if (requestedAmount < minClaimAmount || requestedAmount > maxClaimAmount) {
            revert InvalidAmount();
        }
        if (lossAmount < requestedAmount) revert InvalidClaim();
        if (bytes(reason).length == 0 || evidenceHash == bytes32(0)) revert InvalidClaim();

        claimId = ++claimNonce;
        
        Claim storage claim = claims[claimId];
        claim.id = claimId;
        claim.claimant = msg.sender;
        claim.amount = requestedAmount;
        claim.lossAmount = lossAmount;
        claim.reason = reason;
        claim.evidenceHash = evidenceHash;
        claim.timestamp = block.timestamp;
        claim.approvalDeadline = block.timestamp + VOTING_PERIOD;
        claim.status = ClaimStatus.Pending;

        userClaims[msg.sender].push(claimId);
        metrics.totalClaims++;
        metrics.totalClaimAmount += requestedAmount;

        emit ClaimSubmitted(claimId, msg.sender, requestedAmount);
    }

    /**
     * @notice Vote on a claim as an assessor
     * @param claimId ID of the claim
     * @param approve Whether to approve the claim
     */
    function voteClaim(uint256 claimId, bool approve) 
        external 
        onlyRole(CLAIMS_ASSESSOR_ROLE) 
        nonReentrant 
    {
        Claim storage claim = claims[claimId];
        if (claim.id == 0) revert ClaimNotFound();
        if (claim.status != ClaimStatus.Pending) revert InvalidClaim();
        if (block.timestamp > claim.approvalDeadline) revert VotingClosed();
        if (claim.hasVoted[msg.sender]) revert AlreadyVoted();

        claim.hasVoted[msg.sender] = true;
        
        if (approve) {
            claim.approvals++;
        } else {
            claim.rejections++;
        }

        emit ClaimVoted(claimId, msg.sender, approve);

        // Check if claim has reached decision threshold (3 votes)
        if (claim.approvals >= 3) {
            _approveClaim(claimId);
        } else if (claim.rejections >= 3) {
            _rejectClaim(claimId, "Rejected by assessors");
        }
    }

    /**
     * @notice Execute payout for an approved claim
     * @param claimId ID of the claim
     */
    function executePayout(uint256 claimId) external nonReentrant {
        Claim storage claim = claims[claimId];
        if (claim.id == 0) revert ClaimNotFound();
        if (claim.status != ClaimStatus.Approved) revert ClaimNotApproved();
        if (claim.claimant != msg.sender) revert Unauthorized();

        uint256 payoutAmount = _calculatePayout(claim.amount);
        if (payoutAmount > totalFunds) revert InsufficientFunds();

        claim.status = ClaimStatus.Paid;
        totalFunds -= payoutAmount;
        totalPaidOut += payoutAmount;
        userPayouts[claim.claimant] += payoutAmount;

        btcToken.safeTransfer(claim.claimant, payoutAmount);

        emit ClaimPaid(claimId, claim.claimant, payoutAmount);
    }

    /**
     * @notice Process expired claims
     * @param claimIds Array of claim IDs to process
     */
    function processExpiredClaims(uint256[] calldata claimIds) external {
        for (uint256 i = 0; i < claimIds.length; i++) {
            Claim storage claim = claims[claimIds[i]];
            
            if (claim.status == ClaimStatus.Pending && 
                block.timestamp > claim.approvalDeadline + CLAIM_PERIOD) {
                claim.status = ClaimStatus.Expired;
                emit ClaimRejected(claimIds[i], "Claim expired");
            }
        }
    }

    /**
     * @notice Emergency withdraw by admin
     * @param recipient Address to receive funds
     * @param amount Amount to withdraw
     */
    function emergencyWithdraw(address recipient, uint256 amount) 
        external 
        onlyRole(ADMIN_ROLE) 
        nonReentrant 
    {
        if (amount > totalFunds) revert InsufficientFunds();
        
        totalFunds -= amount;
        btcToken.safeTransfer(recipient, amount);
        
        emit EmergencyWithdraw(recipient, amount);
    }

    /**
     * @notice Update claim parameters
     * @param _minClaimAmount New minimum claim amount
     * @param _maxClaimAmount New maximum claim amount
     */
    function updateParameters(uint256 _minClaimAmount, uint256 _maxClaimAmount) 
        external 
        onlyRole(ADMIN_ROLE) 
    {
        if (_minClaimAmount == 0 || _maxClaimAmount <= _minClaimAmount) {
            revert InvalidAmount();
        }
        
        minClaimAmount = _minClaimAmount;
        maxClaimAmount = _maxClaimAmount;
        
        emit ParametersUpdated(_minClaimAmount, _maxClaimAmount);
    }

    /**
     * @notice Update staking vault address
     * @param newVault New vault address
     */
    function updateVault(address newVault) external onlyRole(ADMIN_ROLE) {
        if (newVault == address(0)) revert InvalidAmount();
        
        revokeRole(VAULT_ROLE, stakingVault);
        stakingVault = newVault;
        grantRole(VAULT_ROLE, newVault);
        
        emit VaultUpdated(newVault);
    }

    /**
     * @notice Get claim details
     * @param claimId ID of the claim
     * @return Claim details
     */
    function getClaim(uint256 claimId) external view returns (
        address claimant,
        uint256 amount,
        uint256 lossAmount,
        string memory reason,
        bytes32 evidenceHash,
        uint256 timestamp,
        ClaimStatus status,
        uint256 approvals,
        uint256 rejections
    ) {
        Claim storage claim = claims[claimId];
        return (
            claim.claimant,
            claim.amount,
            claim.lossAmount,
            claim.reason,
            claim.evidenceHash,
            claim.timestamp,
            claim.status,
            claim.approvals,
            claim.rejections
        );
    }

    /**
     * @notice Get user's claim IDs
     * @param user Address of the user
     * @return Array of claim IDs
     */
    function getUserClaims(address user) external view returns (uint256[] memory) {
        return userClaims[user];
    }

    /**
     * @notice Get insurance metrics
     * @return Current insurance metrics
     */
    function getMetrics() external view returns (
        uint256 fundBalance,
        uint256 totalClaims,
        uint256 approvedClaims,
        uint256 rejectedClaims,
        uint256 averageClaimAmount,
        uint256 coverageRatio
    ) {
        fundBalance = totalFunds;
        totalClaims = metrics.totalClaims;
        approvedClaims = metrics.approvedClaims;
        rejectedClaims = metrics.rejectedClaims;
        averageClaimAmount = totalClaims > 0 ? metrics.totalClaimAmount / totalClaims : 0;
        coverageRatio = totalFunds > 0 ? (totalFunds * BASIS_POINTS) / metrics.totalClaimAmount : 0;
    }

    /**
     * @notice Calculate payout amount with limits
     * @param requestedAmount Amount requested
     * @return Actual payout amount
     */
    function _calculatePayout(uint256 requestedAmount) private view returns (uint256) {
        uint256 maxPayout = (totalFunds * MAX_PAYOUT_BPS) / BASIS_POINTS;
        return requestedAmount > maxPayout ? maxPayout : requestedAmount;
    }

    /**
     * @notice Approve a claim internally
     * @param claimId ID of the claim
     */
    function _approveClaim(uint256 claimId) private {
        claims[claimId].status = ClaimStatus.Approved;
        metrics.approvedClaims++;
        emit ClaimApproved(claimId, _calculatePayout(claims[claimId].amount));
    }

    /**
     * @notice Reject a claim internally
     * @param claimId ID of the claim
     * @param reason Rejection reason
     */
    function _rejectClaim(uint256 claimId, string memory reason) private {
        claims[claimId].status = ClaimStatus.Rejected;
        metrics.rejectedClaims++;
        emit ClaimRejected(claimId, reason);
    }

    /**
     * @notice Pause the contract
     */
    function pause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    /**
     * @notice Unpause the contract
     */
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }
}