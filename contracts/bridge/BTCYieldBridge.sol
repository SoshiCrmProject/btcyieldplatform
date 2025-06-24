// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "../interfaces/ILiquidStaking.sol";

/**
 * @title BTCYieldBridge
 * @notice Cross-chain bridge for stBTC tokens
 * @dev Implements secure bridging with validator consensus
 */
contract BTCYieldBridge is ReentrancyGuard, AccessControl, Pausable {
    using SafeERC20 for IERC20;
    using ECDSA for bytes32;

    // Role definitions
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant VALIDATOR_ROLE = keccak256("VALIDATOR_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");
    bytes32 public constant FEE_MANAGER_ROLE = keccak256("FEE_MANAGER_ROLE");

    // Constants
    uint256 private constant BASIS_POINTS = 10000;
    uint256 private constant MIN_VALIDATORS = 3;
    uint256 private constant SIGNATURE_EXPIRY = 1 hours;
    uint256 private constant NONCE_EXPIRY = 24 hours;
    uint256 private constant MAX_BRIDGE_AMOUNT = 1000 * 10**8; // 1000 BTC
    uint256 private constant MIN_BRIDGE_AMOUNT = 0.01 * 10**8; // 0.01 BTC

    // Chain identifiers
    enum ChainId { 
        Ethereum,
        BSC,
        Polygon,
        Arbitrum,
        Optimism,
        Avalanche,
        Base
    }

    // Bridge request status
    enum BridgeStatus {
        Pending,
        Validated,
        Executed,
        Rejected,
        Expired
    }

    // Bridge request structure
    struct BridgeRequest {
        uint256 requestId;
        address user;
        address token;
        uint256 amount;
        ChainId sourceChain;
        ChainId targetChain;
        uint256 nonce;
        uint256 timestamp;
        uint256 fee;
        BridgeStatus status;
        uint256 validations;
        mapping(address => bool) hasValidated;
    }

    // Chain configuration
    struct ChainConfig {
        bool isActive;
        uint256 confirmations;
        uint256 bridgeFee; // In basis points
        uint256 minAmount;
        uint256 maxAmount;
        address feeRecipient;
    }

    // State variables
    ILiquidStaking public immutable stBTC;
    uint256 public requestNonce;
    uint256 public executedNonce;
    uint256 public requiredValidations;
    uint256 public validatorCount;
    address public treasury;

    // Bridge tracking
    mapping(uint256 => BridgeRequest) public bridgeRequests;
    mapping(address => uint256[]) public userRequests;
    mapping(bytes32 => bool) public processedHashes;
    mapping(uint256 => bool) public usedNonces;
    mapping(ChainId => ChainConfig) public chainConfigs;
    
    // Security
    mapping(address => uint256) public dailyVolume;
    mapping(address => uint256) public lastResetTime;
    uint256 public dailyLimit;
    uint256 public totalBridgedOut;
    uint256 public totalBridgedIn;

    // Validator management
    address[] public validators;
    mapping(address => uint256) public validatorIndex;
    mapping(address => bool) public isValidator;

    // Events
    event BridgeRequested(
        uint256 indexed requestId,
        address indexed user,
        uint256 amount,
        ChainId sourceChain,
        ChainId targetChain
    );
    event BridgeValidated(uint256 indexed requestId, address validator);
    event BridgeExecuted(
        uint256 indexed requestId,
        address indexed user,
        uint256 amount,
        ChainId targetChain
    );
    event BridgeRejected(uint256 indexed requestId, string reason);
    event ValidatorAdded(address indexed validator);
    event ValidatorRemoved(address indexed validator);
    event ChainConfigUpdated(ChainId indexed chain, bool isActive, uint256 fee);
    event DailyLimitUpdated(uint256 newLimit);
    event EmergencyPause(address indexed guardian);
    event FundsRecovered(address indexed token, uint256 amount);

    // Errors
    error InvalidAmount();
    error InvalidChain();
    error InsufficientValidations();
    error RequestNotFound();
    error AlreadyValidated();
    error SignatureExpired();
    error InvalidSignature();
    error DailyLimitExceeded();
    error ChainNotActive();
    error NonceAlreadyUsed();
    error RequestExpired();
    error InsufficientFee();

    modifier onlyValidator() {
        require(isValidator[msg.sender], "Not a validator");
        _;
    }

    /**
     * @notice Initialize the bridge
     * @param _stBTC stBTC token address
     * @param _treasury Treasury address for fees
     * @param _requiredValidations Number of validations required
     * @param _dailyLimit Daily bridging limit
     */
    constructor(
        address _stBTC,
        address _treasury,
        uint256 _requiredValidations,
        uint256 _dailyLimit
    ) {
        if (_stBTC == address(0) || _treasury == address(0)) revert InvalidAmount();
        if (_requiredValidations < MIN_VALIDATORS) revert InvalidAmount();

        stBTC = ILiquidStaking(_stBTC);
        treasury = _treasury;
        requiredValidations = _requiredValidations;
        dailyLimit = _dailyLimit;

        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);
        _grantRole(GUARDIAN_ROLE, msg.sender);
        _grantRole(FEE_MANAGER_ROLE, msg.sender);

        // Initialize chain configurations
        _initializeChains();
    }

    /**
     * @notice Request bridge to another chain
     * @param amount Amount to bridge
     * @param targetChain Target chain ID
     * @param targetAddress Target address on destination chain
     * @return requestId Bridge request ID
     */
    function requestBridge(
        uint256 amount,
        ChainId targetChain,
        address targetAddress
    ) external nonReentrant whenNotPaused returns (uint256 requestId) {
        if (amount < MIN_BRIDGE_AMOUNT || amount > MAX_BRIDGE_AMOUNT) {
            revert InvalidAmount();
        }
        if (targetAddress == address(0)) revert InvalidAmount();
        
        ChainConfig storage config = chainConfigs[targetChain];
        if (!config.isActive) revert ChainNotActive();
        if (amount < config.minAmount || amount > config.maxAmount) {
            revert InvalidAmount();
        }

        // Check daily limit
        _checkDailyLimit(msg.sender, amount);

        // Calculate fee
        uint256 fee = (amount * config.bridgeFee) / BASIS_POINTS;
        uint256 netAmount = amount - fee;

        // Lock tokens
        IERC20(address(stBTC)).safeTransferFrom(msg.sender, address(this), amount);
        
        // Send fee to treasury
        if (fee > 0) {
            IERC20(address(stBTC)).safeTransfer(treasury, fee);
        }

        // Create bridge request
        requestId = ++requestNonce;
        BridgeRequest storage request = bridgeRequests[requestId];
        request.requestId = requestId;
        request.user = msg.sender;
        request.token = address(stBTC);
        request.amount = netAmount;
        request.sourceChain = _getCurrentChain();
        request.targetChain = targetChain;
        request.nonce = requestId;
        request.timestamp = block.timestamp;
        request.fee = fee;
        request.status = BridgeStatus.Pending;

        userRequests[msg.sender].push(requestId);
        totalBridgedOut += amount;

        emit BridgeRequested(requestId, msg.sender, netAmount, request.sourceChain, targetChain);
    }

    /**
     * @notice Validate a bridge request
     * @param requestId Request ID to validate
     */
    function validateBridgeRequest(uint256 requestId) external onlyValidator nonReentrant {
        BridgeRequest storage request = bridgeRequests[requestId];
        
        if (request.requestId == 0) revert RequestNotFound();
        if (request.status != BridgeStatus.Pending) revert InvalidAmount();
        if (request.hasValidated[msg.sender]) revert AlreadyValidated();
        if (block.timestamp > request.timestamp + SIGNATURE_EXPIRY) {
            request.status = BridgeStatus.Expired;
            revert RequestExpired();
        }

        request.hasValidated[msg.sender] = true;
        request.validations++;

        emit BridgeValidated(requestId, msg.sender);

        // Execute if enough validations
        if (request.validations >= requiredValidations) {
            request.status = BridgeStatus.Validated;
            // Note: Actual execution happens on target chain
        }
    }

    /**
     * @notice Execute bridge on target chain
     * @param user Recipient address
     * @param amount Amount to mint
     * @param sourceChain Source chain ID
     * @param nonce Bridge nonce
     * @param signatures Validator signatures
     */
    function executeBridge(
        address user,
        uint256 amount,
        ChainId sourceChain,
        uint256 nonce,
        bytes[] calldata signatures
    ) external nonReentrant whenNotPaused {
        if (amount < MIN_BRIDGE_AMOUNT || amount > MAX_BRIDGE_AMOUNT) {
            revert InvalidAmount();
        }
        if (usedNonces[nonce]) revert NonceAlreadyUsed();
        if (signatures.length < requiredValidations) revert InsufficientValidations();

        // Verify this is the correct target chain
        ChainConfig storage config = chainConfigs[sourceChain];
        if (!config.isActive) revert ChainNotActive();

        // Create message hash
        bytes32 messageHash = keccak256(abi.encodePacked(
            user,
            amount,
            sourceChain,
            _getCurrentChain(),
            nonce,
            address(this)
        ));

        // Verify signatures
        uint256 validSignatures = 0;
        address[] memory signers = new address[](signatures.length);
        
        for (uint256 i = 0; i < signatures.length; i++) {
            address signer = messageHash.toEthSignedMessageHash().recover(signatures[i]);
            
            // Check if valid validator and not duplicate
            if (isValidator[signer]) {
                bool isDuplicate = false;
                for (uint256 j = 0; j < i; j++) {
                    if (signers[j] == signer) {
                        isDuplicate = true;
                        break;
                    }
                }
                
                if (!isDuplicate) {
                    signers[i] = signer;
                    validSignatures++;
                }
            }
        }

        if (validSignatures < requiredValidations) revert InsufficientValidations();

        // Mark nonce as used
        usedNonces[nonce] = true;
        
        // Mint tokens on target chain
        stBTC.mint(user, amount);
        totalBridgedIn += amount;

        emit BridgeExecuted(nonce, user, amount, _getCurrentChain());
    }

    /**
     * @notice Add a validator
     * @param validator Validator address
     */
    function addValidator(address validator) external onlyRole(ADMIN_ROLE) {
        if (validator == address(0)) revert InvalidAmount();
        if (isValidator[validator]) revert InvalidAmount();

        validators.push(validator);
        validatorIndex[validator] = validators.length - 1;
        isValidator[validator] = true;
        validatorCount++;

        grantRole(VALIDATOR_ROLE, validator);
        emit ValidatorAdded(validator);
    }

    /**
     * @notice Remove a validator
     * @param validator Validator address
     */
    function removeValidator(address validator) external onlyRole(ADMIN_ROLE) {
        if (!isValidator[validator]) revert InvalidAmount();

        uint256 index = validatorIndex[validator];
        uint256 lastIndex = validators.length - 1;

        if (index != lastIndex) {
            address lastValidator = validators[lastIndex];
            validators[index] = lastValidator;
            validatorIndex[lastValidator] = index;
        }

        validators.pop();
        delete validatorIndex[validator];
        isValidator[validator] = false;
        validatorCount--;

        revokeRole(VALIDATOR_ROLE, validator);
        emit ValidatorRemoved(validator);
    }

    /**
     * @notice Update chain configuration
     * @param chain Chain ID
     * @param isActive Whether chain is active
     * @param confirmations Required confirmations
     * @param bridgeFee Bridge fee in basis points
     * @param minAmount Minimum bridge amount
     * @param maxAmount Maximum bridge amount
     */
    function updateChainConfig(
        ChainId chain,
        bool isActive,
        uint256 confirmations,
        uint256 bridgeFee,
        uint256 minAmount,
        uint256 maxAmount
    ) external onlyRole(ADMIN_ROLE) {
        if (bridgeFee > 1000) revert InvalidAmount(); // Max 10% fee
        if (minAmount >= maxAmount) revert InvalidAmount();

        chainConfigs[chain] = ChainConfig({
            isActive: isActive,
            confirmations: confirmations,
            bridgeFee: bridgeFee,
            minAmount: minAmount,
            maxAmount: maxAmount,
            feeRecipient: treasury
        });

        emit ChainConfigUpdated(chain, isActive, bridgeFee);
    }

    /**
     * @notice Update daily limit
     * @param newLimit New daily limit
     */
    function updateDailyLimit(uint256 newLimit) external onlyRole(ADMIN_ROLE) {
        dailyLimit = newLimit;
        emit DailyLimitUpdated(newLimit);
    }

    /**
     * @notice Update required validations
     * @param newRequired New required validations
     */
    function updateRequiredValidations(uint256 newRequired) external onlyRole(ADMIN_ROLE) {
        if (newRequired < MIN_VALIDATORS || newRequired > validatorCount) {
            revert InvalidAmount();
        }
        requiredValidations = newRequired;
    }

    /**
     * @notice Emergency pause
     */
    function emergencyPause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
        emit EmergencyPause(msg.sender);
    }

    /**
     * @notice Unpause
     */
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }

    /**
     * @notice Recover stuck funds
     * @param token Token address
     * @param amount Amount to recover
     */
    function recoverFunds(
        address token,
        uint256 amount
    ) external onlyRole(ADMIN_ROLE) nonReentrant {
        if (token == address(0)) {
            payable(treasury).transfer(amount);
        } else {
            IERC20(token).safeTransfer(treasury, amount);
        }
        emit FundsRecovered(token, amount);
    }

    /**
     * @notice Get bridge request details
     * @param requestId Request ID
     * @return user User address
     * @return amount Bridge amount
     * @return sourceChain Source chain
     * @return targetChain Target chain
     * @return status Request status
     * @return validations Number of validations
     */
    function getBridgeRequest(uint256 requestId) external view returns (
        address user,
        uint256 amount,
        ChainId sourceChain,
        ChainId targetChain,
        BridgeStatus status,
        uint256 validations
    ) {
        BridgeRequest storage request = bridgeRequests[requestId];
        return (
            request.user,
            request.amount,
            request.sourceChain,
            request.targetChain,
            request.status,
            request.validations
        );
    }

    /**
     * @notice Get user's bridge requests
     * @param user User address
     * @return Request IDs
     */
    function getUserRequests(address user) external view returns (uint256[] memory) {
        return userRequests[user];
    }

    /**
     * @notice Get all validators
     * @return Validator addresses
     */
    function getValidators() external view returns (address[] memory) {
        return validators;
    }

    /**
     * @notice Check daily limit
     * @param user User address
     * @param amount Amount to bridge
     */
    function _checkDailyLimit(address user, uint256 amount) private {
        if (block.timestamp >= lastResetTime[user] + 1 days) {
            dailyVolume[user] = 0;
            lastResetTime[user] = block.timestamp;
        }

        if (dailyVolume[user] + amount > dailyLimit) {
            revert DailyLimitExceeded();
        }

        dailyVolume[user] += amount;
    }

    /**
     * @notice Get current chain ID
     * @return Current chain ID
     */
    function _getCurrentChain() private view returns (ChainId) {
        uint256 chainId = block.chainid;
        
        if (chainId == 1) return ChainId.Ethereum;
        if (chainId == 56) return ChainId.BSC;
        if (chainId == 137) return ChainId.Polygon;
        if (chainId == 42161) return ChainId.Arbitrum;
        if (chainId == 10) return ChainId.Optimism;
        if (chainId == 43114) return ChainId.Avalanche;
        if (chainId == 8453) return ChainId.Base;
        
        revert InvalidChain();
    }

    /**
     * @notice Initialize chain configurations
     */
    function _initializeChains() private {
        // Ethereum
        chainConfigs[ChainId.Ethereum] = ChainConfig({
            isActive: true,
            confirmations: 12,
            bridgeFee: 30, // 0.3%
            minAmount: 0.1 * 10**8,
            maxAmount: 100 * 10**8,
            feeRecipient: treasury
        });

        // BSC
        chainConfigs[ChainId.BSC] = ChainConfig({
            isActive: true,
            confirmations: 15,
            bridgeFee: 25, // 0.25%
            minAmount: 0.05 * 10**8,
            maxAmount: 50 * 10**8,
            feeRecipient: treasury
        });

        // Polygon
        chainConfigs[ChainId.Polygon] = ChainConfig({
            isActive: true,
            confirmations: 100,
            bridgeFee: 20, // 0.2%
            minAmount: 0.01 * 10**8,
            maxAmount: 50 * 10**8,
            feeRecipient: treasury
        });

        // Arbitrum
        chainConfigs[ChainId.Arbitrum] = ChainConfig({
            isActive: true,
            confirmations: 10,
            bridgeFee: 25, // 0.25%
            minAmount: 0.01 * 10**8,
            maxAmount: 100 * 10**8,
            feeRecipient: treasury
        });

        // Optimism
        chainConfigs[ChainId.Optimism] = ChainConfig({
            isActive: true,
            confirmations: 10,
            bridgeFee: 25, // 0.25%
            minAmount: 0.01 * 10**8,
            maxAmount: 100 * 10**8,
            feeRecipient: treasury
        });
    }
}