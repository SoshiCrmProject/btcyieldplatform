// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

/**
 * @title IStakingVault
 * @notice Interface for the BTCYield Staking Vault
 * @dev Defines all external functions for the staking vault
 */
interface IStakingVault {
    // Events
    event Staked(address indexed user, uint256 amount, uint256 shares);
    event Unstaked(address indexed user, uint256 amount, uint256 shares);
    event RewardsDistributed(uint256 amount, uint256 totalShares);
    event YieldGenerated(address indexed strategy, uint256 amount);
    event EmergencyWithdraw(address indexed user, uint256 amount);
    event StrategyAdded(address indexed strategy, uint256 allocation);
    event StrategyRemoved(address indexed strategy);
    event StrategyAllocationUpdated(address indexed strategy, uint256 newAllocation);
    event FeeUpdated(uint256 newFeeBps);
    event MinStakeUpdated(uint256 newMinStake);
    event MaxStakeUpdated(uint256 newMaxStake);
    event Paused(address account);
    event Unpaused(address account);

    // Errors
    error AmountTooLow();
    error AmountTooHigh();
    error InsufficientBalance();
    error InsufficientShares();
    error UnstakeDelayNotMet();
    error StrategyNotActive();
    error InvalidStrategy();
    error InvalidAllocation();
    error ZeroAddress();
    error ZeroAmount();
    error ContractPaused();
    error UnauthorizedAccess();
    error ExceedsMaxSlippage();

    // Structs
    struct UserInfo {
        uint256 stakedAmount;
        uint256 shares;
        uint256 lastStakeBlock;
        uint256 pendingRewards;
        uint256 rewardDebt;
        uint256 unstakeRequestBlock;
        uint256 unstakeRequestAmount;
    }

    struct StrategyInfo {
        address strategy;
        uint256 allocation; // Basis points (10000 = 100%)
        uint256 totalDeposited;
        bool isActive;
        uint256 lastHarvestBlock;
    }

    // State Variables Getters
    function totalStaked() external view returns (uint256);
    function totalShares() external view returns (uint256);
    function stakingToken() external view returns (address);
    function liquidStakingToken() external view returns (address);
    function treasury() external view returns (address);
    function insuranceFund() external view returns (address);
    function protocolFeeBps() external view returns (uint256);
    function performanceFeeBps() external view returns (uint256);
    function minStakeAmount() external view returns (uint256);
    function maxStakeAmount() external view returns (uint256);
    function unstakeDelayBlocks() external view returns (uint256);
    function paused() external view returns (bool);

    // User Functions
    function stake(uint256 amount) external returns (uint256 shares);
    function unstake(uint256 shares) external returns (uint256 amount);
    function requestUnstake(uint256 shares) external;
    function executeUnstake() external returns (uint256 amount);
    function compound() external;
    function emergencyWithdraw() external;
    
    // View Functions
    function getUserInfo(address user) external view returns (UserInfo memory);
    function pendingRewards(address user) external view returns (uint256);
    function shareToAmount(uint256 shares) external view returns (uint256);
    function amountToShare(uint256 amount) external view returns (uint256);
    function getActiveStrategies() external view returns (address[] memory);
    function getStrategyInfo(address strategy) external view returns (StrategyInfo memory);
    
    // Admin Functions
    function addStrategy(address strategy, uint256 allocation) external;
    function removeStrategy(address strategy) external;
    function updateStrategyAllocation(address strategy, uint256 newAllocation) external;
    function harvest() external returns (uint256 totalYield);
    function rebalance() external;
    function setProtocolFee(uint256 newFeeBps) external;
    function setPerformanceFee(uint256 newFeeBps) external;
    function setMinStakeAmount(uint256 newMinStake) external;
    function setMaxStakeAmount(uint256 newMaxStake) external;
    function setUnstakeDelay(uint256 newDelayBlocks) external;
    function setTreasury(address newTreasury) external;
    function setInsuranceFund(address newInsuranceFund) external;
    function pause() external;
    function unpause() external;
    function recoverERC20(address token, uint256 amount) external;
}