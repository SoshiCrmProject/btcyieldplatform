// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title EmergencyModule
 * @notice Handles emergency operations and system recovery
 * @dev Implements circuit breakers and emergency procedures
 */
contract EmergencyModule is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // Role definitions
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");
    bytes32 public constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");
    bytes32 public constant MONITOR_ROLE = keccak256("MONITOR_ROLE");

    // Emergency states
    enum EmergencyState {
        Normal,
        Alert,
        Paused,
        Emergency,
        Recovery
    }

    // Emergency types
    enum EmergencyType {
        SecurityBreach,
        MarketCrash,
        TechnicalFailure,
        GovernanceAttack,
        OracleFailure,
        LiquidityCrisis
    }

    // Emergency action
    struct EmergencyAction {
        uint256 id;
        EmergencyType emergencyType;
        address proposer;
        address[] targets;
        bytes[] calldatas;
        string description;
        uint256 timestamp;
        uint256 executionDelay;
        bool executed;
        bool cancelled;
        uint256 confirmations;
        mapping(address => bool) hasConfirmed;
    }

    // System component
    struct SystemComponent {
        address contractAddress;
        string name;
        bool isPausable;
        bool isUpgradeable;
        bool isPaused;
        uint256 lastHealthCheck;
    }

    // Health metrics
    struct HealthMetrics {
        uint256 lastCheckTime;
        uint256 totalValue;
        uint256 userCount;
        uint256 transactionCount;
        bool isHealthy;
        string status;
    }

    // Constants
    uint256 private constant EMERGENCY_DELAY = 15 minutes;
    uint256 private constant RECOVERY_DELAY = 1 hours;
    uint256 private constant MAX_COMPONENTS = 50;
    uint256 private constant HEALTH_CHECK_INTERVAL = 1 hours;
    uint256 private constant REQUIRED_CONFIRMATIONS = 2;

    // State variables
    EmergencyState public currentState;
    uint256 public emergencyNonce;
    uint256 public lastEmergencyTime;
    uint256 public lastRecoveryTime;
    bool public autoRecoveryEnabled;
    uint256 public autoRecoveryDelay;

    // Component registry
    address[] public componentList;
    mapping(address => SystemComponent) public components;
    mapping(address => uint256) public componentIndex;
    mapping(address => HealthMetrics) public healthMetrics;

    // Emergency actions
    mapping(uint256 => EmergencyAction) public emergencyActions;

    // Circuit breaker thresholds
    uint256 public priceDropThreshold; // Basis points
    uint256 public withdrawalRateThreshold; // Per hour
    uint256 public failureCountThreshold; // Number of failures

    // Monitoring metrics
    uint256 public priceDropEvents;
    uint256 public withdrawalRateEvents;
    uint256 public failureCount;
    uint256 public lastResetTime;

    // Events
    event EmergencyStateChanged(EmergencyState oldState, EmergencyState newState);
    event EmergencyActionProposed(uint256 indexed actionId, EmergencyType emergencyType);
    event EmergencyActionConfirmed(uint256 indexed actionId, address confirmer);
    event EmergencyActionExecuted(uint256 indexed actionId);
    event EmergencyActionCancelled(uint256 indexed actionId);
    event ComponentRegistered(address indexed component, string name);
    event ComponentPaused(address indexed component);
    event ComponentUnpaused(address indexed component);
    event HealthCheckPerformed(address indexed component, bool isHealthy);
    event CircuitBreakerTriggered(string reason);
    event RecoveryInitiated(uint256 recoveryTime);
    event ThresholdUpdated(string threshold, uint256 value);

    // Errors
    error InvalidState();
    error InvalidComponent();
    error ActionNotFound();
    error AlreadyConfirmed();
    error InsufficientConfirmations();
    error ExecutionDelayNotMet();
    error AlreadyExecuted();
    error TooManyComponents();
    error ComponentNotFound();
    error RecoveryNotReady();
    error InvalidThreshold();

    modifier onlyInState(EmergencyState state) {
        if (currentState != state) revert InvalidState();
        _;
    }

    modifier onlyInEmergency() {
        if (currentState != EmergencyState.Emergency && 
            currentState != EmergencyState.Paused) {
            revert InvalidState();
        }
        _;
    }

    /**
     * @notice Initialize the emergency module
     */
    constructor() {
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(GUARDIAN_ROLE, msg.sender);
        _grantRole(EXECUTOR_ROLE, msg.sender);
        _grantRole(MONITOR_ROLE, msg.sender);

        currentState = EmergencyState.Normal;
        autoRecoveryEnabled = true;
        autoRecoveryDelay = 24 hours;

        // Set default thresholds
        priceDropThreshold = 2000; // 20%
        withdrawalRateThreshold = 50; // 50 per hour
        failureCountThreshold = 5;
        
        lastResetTime = block.timestamp;
    }

    /**
     * @notice Register a system component
     * @param contractAddress Address of the component
     * @param name Name of the component
     * @param isPausable Whether component can be paused
     * @param isUpgradeable Whether component is upgradeable
     */
    function registerComponent(
        address contractAddress,
        string calldata name,
        bool isPausable,
        bool isUpgradeable
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (contractAddress == address(0)) revert InvalidComponent();
        if (components[contractAddress].contractAddress != address(0)) {
            revert InvalidComponent();
        }
        if (componentList.length >= MAX_COMPONENTS) revert TooManyComponents();

        componentList.push(contractAddress);
        componentIndex[contractAddress] = componentList.length - 1;

        components[contractAddress] = SystemComponent({
            contractAddress: contractAddress,
            name: name,
            isPausable: isPausable,
            isUpgradeable: isUpgradeable,
            isPaused: false,
            lastHealthCheck: block.timestamp
        });

        emit ComponentRegistered(contractAddress, name);
    }

    /**
     * @notice Trigger emergency state
     * @param emergencyType Type of emergency
     * @param description Description of the emergency
     */
    function triggerEmergency(
        EmergencyType emergencyType,
        string calldata description
    ) external onlyRole(GUARDIAN_ROLE) {
        EmergencyState oldState = currentState;
        
        if (emergencyType == EmergencyType.SecurityBreach ||
            emergencyType == EmergencyType.GovernanceAttack) {
            currentState = EmergencyState.Emergency;
        } else {
            currentState = EmergencyState.Paused;
        }

        lastEmergencyTime = block.timestamp;
        
        // Auto-pause all pausable components
        _pauseAllComponents();

        emit EmergencyStateChanged(oldState, currentState);
        emit CircuitBreakerTriggered(description);
    }

    /**
     * @notice Propose emergency action
     * @param emergencyType Type of emergency
     * @param targets Target addresses
     * @param calldatas Encoded function calls
     * @param description Action description
     * @return actionId The action ID
     */
    function proposeEmergencyAction(
        EmergencyType emergencyType,
        address[] calldata targets,
        bytes[] calldata calldatas,
        string calldata description
    ) external onlyRole(GUARDIAN_ROLE) onlyInEmergency returns (uint256 actionId) {
        if (targets.length != calldatas.length) revert InvalidComponent();
        
        actionId = ++emergencyNonce;
        EmergencyAction storage action = emergencyActions[actionId];
        
        action.id = actionId;
        action.emergencyType = emergencyType;
        action.proposer = msg.sender;
        action.targets = targets;
        action.calldatas = calldatas;
        action.description = description;
        action.timestamp = block.timestamp;
        action.executionDelay = EMERGENCY_DELAY;

        emit EmergencyActionProposed(actionId, emergencyType);
    }

    /**
     * @notice Confirm emergency action
     * @param actionId Action ID to confirm
     */
    function confirmEmergencyAction(uint256 actionId) external onlyRole(GUARDIAN_ROLE) {
        EmergencyAction storage action = emergencyActions[actionId];
        if (action.id == 0) revert ActionNotFound();
        if (action.executed || action.cancelled) revert AlreadyExecuted();
        if (action.hasConfirmed[msg.sender]) revert AlreadyConfirmed();

        action.hasConfirmed[msg.sender] = true;
        action.confirmations++;

        emit EmergencyActionConfirmed(actionId, msg.sender);

        if (action.confirmations >= REQUIRED_CONFIRMATIONS) {
            _executeEmergencyAction(actionId);
        }
    }

    /**
     * @notice Execute emergency action
     * @param actionId Action ID to execute
     */
    function _executeEmergencyAction(uint256 actionId) private {
        EmergencyAction storage action = emergencyActions[actionId];
        if (block.timestamp < action.timestamp + action.executionDelay) {
            revert ExecutionDelayNotMet();
        }

        action.executed = true;

        for (uint256 i = 0; i < action.targets.length; i++) {
            (bool success,) = action.targets[i].call(action.calldatas[i]);
            require(success, "Emergency action failed");
        }

        emit EmergencyActionExecuted(actionId);
    }

    /**
     * @notice Initiate recovery process
     */
    function initiateRecovery() external onlyRole(EXECUTOR_ROLE) onlyInEmergency {
        currentState = EmergencyState.Recovery;
        lastRecoveryTime = block.timestamp;
        
        emit RecoveryInitiated(block.timestamp + RECOVERY_DELAY);
    }

    /**
     * @notice Complete recovery and return to normal
     */
    function completeRecovery() external onlyRole(EXECUTOR_ROLE) {
        if (currentState != EmergencyState.Recovery) revert InvalidState();
        if (block.timestamp < lastRecoveryTime + RECOVERY_DELAY) {
            revert RecoveryNotReady();
        }

        // Perform health checks
        bool allHealthy = _performHealthChecks();
        if (!allHealthy) revert RecoveryNotReady();

        currentState = EmergencyState.Normal;
        
        // Unpause all components
        _unpauseAllComponents();

        emit EmergencyStateChanged(EmergencyState.Recovery, EmergencyState.Normal);
    }

    /**
     * @notice Pause a specific component
     * @param component Address of component to pause
     */
    function pauseComponent(address component) external onlyRole(GUARDIAN_ROLE) {
        SystemComponent storage comp = components[component];
        if (comp.contractAddress == address(0)) revert ComponentNotFound();
        if (!comp.isPausable) revert InvalidComponent();
        if (comp.isPaused) return;

        comp.isPaused = true;
        IPausable(component).pause();
        
        emit ComponentPaused(component);
    }

    /**
     * @notice Unpause a specific component
     * @param component Address of component to unpause
     */
    function unpauseComponent(address component) external onlyRole(EXECUTOR_ROLE) {
        SystemComponent storage comp = components[component];
        if (comp.contractAddress == address(0)) revert ComponentNotFound();
        if (!comp.isPausable) revert InvalidComponent();
        if (!comp.isPaused) return;

        comp.isPaused = false;
        IPausable(component).unpause();
        
        emit ComponentUnpaused(component);
    }

    /**
     * @notice Monitor system health
     * @param priceDropDetected Whether price drop was detected
     * @param highWithdrawalRate Whether withdrawal rate is high
     * @param systemFailure Whether system failure occurred
     */
    function monitorHealth(
        bool priceDropDetected,
        bool highWithdrawalRate,
        bool systemFailure
    ) external onlyRole(MONITOR_ROLE) {
        // Reset counters daily
        if (block.timestamp > lastResetTime + 1 days) {
            priceDropEvents = 0;
            withdrawalRateEvents = 0;
            failureCount = 0;
            lastResetTime = block.timestamp;
        }

        // Update counters
        if (priceDropDetected) priceDropEvents++;
        if (highWithdrawalRate) withdrawalRateEvents++;
        if (systemFailure) failureCount++;

        // Check thresholds and trigger emergency if needed
        if (priceDropEvents >= priceDropThreshold ||
            withdrawalRateEvents >= withdrawalRateThreshold ||
            failureCount >= failureCountThreshold) {
            
            this.triggerEmergency(
                EmergencyType.MarketCrash,
                "Automated trigger: threshold exceeded"
            );
        }
    }

    /**
     * @notice Update monitoring thresholds
     * @param _priceDropThreshold New price drop threshold
     * @param _withdrawalRateThreshold New withdrawal rate threshold
     * @param _failureCountThreshold New failure count threshold
     */
    function updateThresholds(
        uint256 _priceDropThreshold,
        uint256 _withdrawalRateThreshold,
        uint256 _failureCountThreshold
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_priceDropThreshold == 0 || _priceDropThreshold > 10000) {
            revert InvalidThreshold();
        }
        
        priceDropThreshold = _priceDropThreshold;
        withdrawalRateThreshold = _withdrawalRateThreshold;
        failureCountThreshold = _failureCountThreshold;

        emit ThresholdUpdated("priceDropThreshold", _priceDropThreshold);
        emit ThresholdUpdated("withdrawalRateThreshold", _withdrawalRateThreshold);
        emit ThresholdUpdated("failureCountThreshold", _failureCountThreshold);
    }

    /**
     * @notice Emergency token rescue
     * @param token Token to rescue
     * @param to Recipient address
     * @param amount Amount to rescue
     */
    function emergencyTokenRescue(
        address token,
        address to,
        uint256 amount
    ) external onlyRole(GUARDIAN_ROLE) onlyInEmergency nonReentrant {
        IERC20(token).safeTransfer(to, amount);
    }

    /**
     * @notice Get component details
     * @param component Component address
     * @return Component details
     */
    function getComponent(address component) external view returns (
        string memory name,
        bool isPausable,
        bool isUpgradeable,
        bool isPaused,
        uint256 lastHealthCheck
    ) {
        SystemComponent storage comp = components[component];
        return (
            comp.name,
            comp.isPausable,
            comp.isUpgradeable,
            comp.isPaused,
            comp.lastHealthCheck
        );
    }

    /**
     * @notice Pause all pausable components
     */
    function _pauseAllComponents() private {
        for (uint256 i = 0; i < componentList.length; i++) {
            SystemComponent storage comp = components[componentList[i]];
            if (comp.isPausable && !comp.isPaused) {
                comp.isPaused = true;
                try IPausable(comp.contractAddress).pause() {
                    emit ComponentPaused(comp.contractAddress);
                } catch {
                    // Log failure but continue
                }
            }
        }
    }

    /**
     * @notice Unpause all components
     */
    function _unpauseAllComponents() private {
        for (uint256 i = 0; i < componentList.length; i++) {
            SystemComponent storage comp = components[componentList[i]];
            if (comp.isPausable && comp.isPaused) {
                comp.isPaused = false;
                try IPausable(comp.contractAddress).unpause() {
                    emit ComponentUnpaused(comp.contractAddress);
                } catch {
                    // Log failure but continue
                }
            }
        }
    }

    /**
     * @notice Perform health checks on all components
     * @return allHealthy Whether all components are healthy
     */
    function _performHealthChecks() private returns (bool allHealthy) {
        allHealthy = true;
        
        for (uint256 i = 0; i < componentList.length; i++) {
            address component = componentList[i];
            
            try IHealthCheck(component).healthCheck() returns (bool isHealthy) {
                healthMetrics[component].isHealthy = isHealthy;
                healthMetrics[component].lastCheckTime = block.timestamp;
                
                if (!isHealthy) allHealthy = false;
                
                emit HealthCheckPerformed(component, isHealthy);
            } catch {
                allHealthy = false;
            }
        }
    }
}

// Interfaces
interface IPausable {
    function pause() external;
    function unpause() external;
}

interface IHealthCheck {
    function healthCheck() external view returns (bool);
}