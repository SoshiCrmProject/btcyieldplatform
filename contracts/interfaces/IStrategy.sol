// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

/**
 * @title IStrategy
 * @notice Interface for yield generation strategies
 * @dev All strategies must implement this interface
 */
interface IStrategy {
    // Events
    event Deposited(uint256 amount);
    event Withdrawn(uint256 amount);
    event Harvested(uint256 yield);
    event EmergencyWithdrawn(uint256 amount);
    event PerformanceFeeUpdated(uint256 newFee);
    event VaultUpdated(address newVault);
    event KeeperUpdated(address newKeeper);

    // Errors
    error OnlyVault();
    error OnlyKeeper();
    error InvalidAmount();
    error InsufficientBalance();
    error HarvestFailed();
    error WithdrawFailed();
    error StrategyPaused();
    error InvalidFee();

    // View functions
    function vault() external view returns (address);
    function keeper() external view returns (address);
    function want() external view returns (address);
    function performanceFeeBps() external view returns (uint256);
    function lastHarvest() external view returns (uint256);
    function isPaused() external view returns (bool);
    
    // Strategy information
    function balanceOf() external view returns (uint256);
    function balanceOfWant() external view returns (uint256);
    function balanceOfPool() external view returns (uint256);
    function estimatedTotalAssets() external view returns (uint256);
    function pendingRewards() external view returns (uint256);
    function apr() external view returns (uint256);
    function apy() external view returns (uint256);

    // Core functions
    function deposit(uint256 amount) external returns (uint256 deposited);
    function withdraw(uint256 amount) external returns (uint256 withdrawn);
    function harvest() external returns (uint256 yield);
    function compound() external returns (uint256 compounded);
    
    // Emergency functions
    function pause() external;
    function unpause() external;
    function emergencyWithdraw() external returns (uint256 amount);
    function migrate(address newStrategy) external;
    
    // Admin functions
    function setPerformanceFee(uint256 feeBps) external;
    function setVault(address newVault) external;
    function setKeeper(address newKeeper) external;
    function sweep(address token) external;
}