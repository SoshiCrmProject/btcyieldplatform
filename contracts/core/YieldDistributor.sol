// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title YieldDistributor
 * @notice Manages yield distribution across multiple recipients
 * @dev Handles complex yield routing with multiple distribution strategies
 */
contract YieldDistributor is AccessControl, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // Role definitions
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant DISTRIBUTOR_ROLE = keccak256("DISTRIBUTOR_ROLE");
    bytes32 public constant STRATEGIST_ROLE = keccak256("STRATEGIST_ROLE");

    // Constants
    uint256 private constant BASIS_POINTS = 10000;
    uint256 private constant MAX_RECIPIENTS = 50;
    uint256 private constant MIN_DISTRIBUTION_AMOUNT = 1e6; // 0.01 BTC
    uint256 private constant DISTRIBUTION_DELAY = 1 hours;

    // Distribution configuration
    struct Recipient {
        address recipient;
        uint256 allocation; // In basis points
        uint256 distributed;
        bool isActive;
        string description;
    }

    struct DistributionBatch {
        uint256 id;
        uint256 totalAmount;
        uint256 timestamp;
        uint256 recipientCount;
        mapping(address => uint256) amounts;
        bool executed;
    }

    struct YieldMetrics {
        uint256 totalDistributed;
        uint256 totalBatches;
        uint256 averageYield;
        uint256 lastDistribution;
        uint256 pendingYield;
    }

    // State variables
    IERC20 public immutable yieldToken;
    address public stakingVault;
    address public treasury;
    uint256 public totalAllocation;
    uint256 public lastDistributionTime;
    uint256 public minDistributionAmount;
    uint256 public distributionNonce;

    // Recipients management
    address[] public recipientList;
    mapping(address => Recipient) public recipients;
    mapping(address => uint256) public recipientIndex;
    
    // Distribution tracking
    mapping(uint256 => DistributionBatch) public distributions;
    YieldMetrics public metrics;

    // Auto-distribution settings
    bool public autoDistributeEnabled;
    uint256 public autoDistributeThreshold;
    uint256 public autoDistributeInterval;

    // Events
    event RecipientAdded(address indexed recipient, uint256 allocation, string description);
    event RecipientUpdated(address indexed recipient, uint256 newAllocation);
    event RecipientRemoved(address indexed recipient);
    event YieldDistributed(uint256 indexed batchId, uint256 totalAmount, uint256 recipientCount);
    event DistributionExecuted(uint256 indexed batchId, address indexed recipient, uint256 amount);
    event AutoDistributionConfigured(bool enabled, uint256 threshold, uint256 interval);
    event EmergencyWithdraw(address indexed token, uint256 amount);
    event TreasuryUpdated(address indexed newTreasury);
    event MinDistributionUpdated(uint256 newMinimum);

    // Errors
    error InvalidRecipient();
    error InvalidAllocation();
    error TooManyRecipients();
    error RecipientNotFound();
    error AllocationExceeded();
    error InsufficientYield();
    error DistributionTooSoon();
    error BatchNotFound();
    error BatchAlreadyExecuted();
    error NoRecipientsConfigured();
    error ZeroAmount();

    /**
     * @notice Initialize the yield distributor
     * @param _yieldToken Address of the yield token (BTC)
     * @param _stakingVault Address of the staking vault
     * @param _treasury Address of the treasury
     */
    constructor(
        address _yieldToken,
        address _stakingVault,
        address _treasury
    ) {
        if (_yieldToken == address(0) || _stakingVault == address(0) || _treasury == address(0)) {
            revert InvalidRecipient();
        }

        yieldToken = IERC20(_yieldToken);
        stakingVault = _stakingVault;
        treasury = _treasury;
        minDistributionAmount = MIN_DISTRIBUTION_AMOUNT;
        autoDistributeThreshold = 1e8; // 1 BTC
        autoDistributeInterval = 24 hours;

        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);
        _grantRole(DISTRIBUTOR_ROLE, _stakingVault);
        _grantRole(STRATEGIST_ROLE, msg.sender);
    }

    /**
     * @notice Add a new recipient
     * @param recipient Address of the recipient
     * @param allocation Allocation in basis points
     * @param description Description of the recipient
     */
    function addRecipient(
        address recipient,
        uint256 allocation,
        string calldata description
    ) external onlyRole(ADMIN_ROLE) {
        if (recipient == address(0)) revert InvalidRecipient();
        if (allocation == 0 || allocation > BASIS_POINTS) revert InvalidAllocation();
        if (recipients[recipient].recipient != address(0)) revert InvalidRecipient();
        if (recipientList.length >= MAX_RECIPIENTS) revert TooManyRecipients();
        if (totalAllocation + allocation > BASIS_POINTS) revert AllocationExceeded();

        recipientList.push(recipient);
        recipientIndex[recipient] = recipientList.length - 1;
        
        recipients[recipient] = Recipient({
            recipient: recipient,
            allocation: allocation,
            distributed: 0,
            isActive: true,
            description: description
        });

        totalAllocation += allocation;

        emit RecipientAdded(recipient, allocation, description);
    }

    /**
     * @notice Update recipient allocation
     * @param recipient Address of the recipient
     * @param newAllocation New allocation in basis points
     */
    function updateRecipient(
        address recipient,
        uint256 newAllocation
    ) external onlyRole(ADMIN_ROLE) {
        Recipient storage recipientData = recipients[recipient];
        if (recipientData.recipient == address(0)) revert RecipientNotFound();
        if (newAllocation > BASIS_POINTS) revert InvalidAllocation();

        uint256 oldAllocation = recipientData.allocation;
        uint256 newTotal = totalAllocation - oldAllocation + newAllocation;
        
        if (newTotal > BASIS_POINTS) revert AllocationExceeded();

        recipientData.allocation = newAllocation;
        totalAllocation = newTotal;

        emit RecipientUpdated(recipient, newAllocation);
    }

    /**
     * @notice Remove a recipient
     * @param recipient Address of the recipient to remove
     */
    function removeRecipient(address recipient) external onlyRole(ADMIN_ROLE) {
        Recipient storage recipientData = recipients[recipient];
        if (recipientData.recipient == address(0)) revert RecipientNotFound();

        uint256 index = recipientIndex[recipient];
        uint256 lastIndex = recipientList.length - 1;

        // Move last element to removed position
        if (index != lastIndex) {
            address lastRecipient = recipientList[lastIndex];
            recipientList[index] = lastRecipient;
            recipientIndex[lastRecipient] = index;
        }

        recipientList.pop();
        totalAllocation -= recipientData.allocation;
        
        delete recipientIndex[recipient];
        delete recipients[recipient];

        emit RecipientRemoved(recipient);
    }

    /**
     * @notice Distribute yield to all recipients
     * @return batchId The ID of the distribution batch
     */
    function distributeYield() external nonReentrant whenNotPaused returns (uint256 batchId) {
        if (!hasRole(DISTRIBUTOR_ROLE, msg.sender) && !hasRole(STRATEGIST_ROLE, msg.sender)) {
            revert InvalidRecipient();
        }
        
        if (block.timestamp < lastDistributionTime + DISTRIBUTION_DELAY) {
            revert DistributionTooSoon();
        }
        
        if (recipientList.length == 0) revert NoRecipientsConfigured();

        uint256 availableYield = yieldToken.balanceOf(address(this));
        if (availableYield < minDistributionAmount) revert InsufficientYield();

        batchId = ++distributionNonce;
        DistributionBatch storage batch = distributions[batchId];
        batch.id = batchId;
        batch.totalAmount = availableYield;
        batch.timestamp = block.timestamp;
        batch.recipientCount = 0;

        // Calculate distributions
        uint256 totalDistributed = 0;
        uint256 remainingAllocation = totalAllocation;

        for (uint256 i = 0; i < recipientList.length; i++) {
            address recipientAddr = recipientList[i];
            Recipient storage recipient = recipients[recipientAddr];
            
            if (recipient.isActive && recipient.allocation > 0) {
                uint256 amount;
                
                // Last recipient gets remaining to avoid rounding issues
                if (i == recipientList.length - 1 && remainingAllocation > 0) {
                    amount = availableYield - totalDistributed;
                } else {
                    amount = (availableYield * recipient.allocation) / BASIS_POINTS;
                }

                if (amount > 0) {
                    batch.amounts[recipientAddr] = amount;
                    batch.recipientCount++;
                    totalDistributed += amount;
                    remainingAllocation -= recipient.allocation;
                }
            }
        }

        // Handle unallocated yield (send to treasury)
        if (totalAllocation < BASIS_POINTS) {
            uint256 unallocated = availableYield - totalDistributed;
            if (unallocated > 0) {
                batch.amounts[treasury] = batch.amounts[treasury] + unallocated;
                if (batch.amounts[treasury] == unallocated) {
                    batch.recipientCount++;
                }
            }
        }

        lastDistributionTime = block.timestamp;
        metrics.totalBatches++;
        metrics.pendingYield = 0;

        emit YieldDistributed(batchId, availableYield, batch.recipientCount);

        // Execute distribution immediately
        _executeBatch(batchId);

        return batchId;
    }

    /**
     * @notice Execute a distribution batch
     * @param batchId ID of the batch to execute
     */
    function _executeBatch(uint256 batchId) private {
        DistributionBatch storage batch = distributions[batchId];
        if (batch.id == 0) revert BatchNotFound();
        if (batch.executed) revert BatchAlreadyExecuted();

        batch.executed = true;

        // Distribute to all recipients
        for (uint256 i = 0; i < recipientList.length; i++) {
            address recipient = recipientList[i];
            uint256 amount = batch.amounts[recipient];
            
            if (amount > 0) {
                recipients[recipient].distributed += amount;
                yieldToken.safeTransfer(recipient, amount);
                
                metrics.totalDistributed += amount;
                emit DistributionExecuted(batchId, recipient, amount);
            }
        }

        // Distribute to treasury if any
        uint256 treasuryAmount = batch.amounts[treasury];
        if (treasuryAmount > 0) {
            yieldToken.safeTransfer(treasury, treasuryAmount);
            metrics.totalDistributed += treasuryAmount;
            emit DistributionExecuted(batchId, treasury, treasuryAmount);
        }

        metrics.lastDistribution = block.timestamp;
    }

    /**
     * @notice Check and execute auto-distribution if conditions are met
     */
    function checkAutoDistribute() external {
        if (!autoDistributeEnabled) return;
        
        uint256 balance = yieldToken.balanceOf(address(this));
        uint256 timeSinceLastDistribution = block.timestamp - lastDistributionTime;
        
        if (balance >= autoDistributeThreshold || 
            timeSinceLastDistribution >= autoDistributeInterval) {
            if (balance >= minDistributionAmount) {
                this.distributeYield();
            }
        }
    }

    /**
     * @notice Configure auto-distribution settings
     * @param enabled Whether auto-distribution is enabled
     * @param threshold Minimum balance to trigger distribution
     * @param interval Maximum time between distributions
     */
    function configureAutoDistribution(
        bool enabled,
        uint256 threshold,
        uint256 interval
    ) external onlyRole(ADMIN_ROLE) {
        autoDistributeEnabled = enabled;
        autoDistributeThreshold = threshold;
        autoDistributeInterval = interval;
        
        emit AutoDistributionConfigured(enabled, threshold, interval);
    }

    /**
     * @notice Update minimum distribution amount
     * @param newMinimum New minimum distribution amount
     */
    function updateMinDistribution(uint256 newMinimum) external onlyRole(ADMIN_ROLE) {
        minDistributionAmount = newMinimum;
        emit MinDistributionUpdated(newMinimum);
    }

    /**
     * @notice Update treasury address
     * @param newTreasury New treasury address
     */
    function updateTreasury(address newTreasury) external onlyRole(ADMIN_ROLE) {
        if (newTreasury == address(0)) revert InvalidRecipient();
        treasury = newTreasury;
        emit TreasuryUpdated(newTreasury);
    }

    /**
     * @notice Get all active recipients
     * @return Active recipient addresses and allocations
     */
    function getActiveRecipients() external view returns (
        address[] memory addresses,
        uint256[] memory allocations,
        uint256[] memory distributed
    ) {
        uint256 activeCount = 0;
        for (uint256 i = 0; i < recipientList.length; i++) {
            if (recipients[recipientList[i]].isActive) {
                activeCount++;
            }
        }

        addresses = new address[](activeCount);
        allocations = new uint256[](activeCount);
        distributed = new uint256[](activeCount);

        uint256 index = 0;
        for (uint256 i = 0; i < recipientList.length; i++) {
            Recipient storage recipient = recipients[recipientList[i]];
            if (recipient.isActive) {
                addresses[index] = recipient.recipient;
                allocations[index] = recipient.allocation;
                distributed[index] = recipient.distributed;
                index++;
            }
        }
    }

    /**
     * @notice Get distribution batch details
     * @param batchId ID of the batch
     * @return totalAmount Total amount in the batch
     * @return timestamp When the batch was created
     * @return executed Whether the batch has been executed
     * @return recipientCount Number of recipients
     */
    function getDistributionBatch(uint256 batchId) external view returns (
        uint256 totalAmount,
        uint256 timestamp,
        bool executed,
        uint256 recipientCount
    ) {
        DistributionBatch storage batch = distributions[batchId];
        return (
            batch.totalAmount,
            batch.timestamp,
            batch.executed,
            batch.recipientCount
        );
    }

    /**
     * @notice Get pending yield amount
     * @return Amount of yield pending distribution
     */
    function getPendingYield() external view returns (uint256) {
        return yieldToken.balanceOf(address(this));
    }

    /**
     * @notice Emergency withdraw tokens
     * @param token Address of the token to withdraw
     * @param amount Amount to withdraw
     */
    function emergencyWithdraw(
        address token,
        uint256 amount
    ) external onlyRole(ADMIN_ROLE) nonReentrant {
        if (amount == 0) revert ZeroAmount();
        
        IERC20(token).safeTransfer(treasury, amount);
        emit EmergencyWithdraw(token, amount);
    }

    /**
     * @notice Pause distributions
     */
    function pause() external onlyRole(ADMIN_ROLE) {
        _pause();
    }

    /**
     * @notice Unpause distributions
     */
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }
}