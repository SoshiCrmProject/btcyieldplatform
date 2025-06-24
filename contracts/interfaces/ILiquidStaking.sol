// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title ILiquidStaking
 * @notice Interface for the stBTC liquid staking token
 * @dev ERC20 token with rebasing functionality
 */
interface ILiquidStaking is IERC20 {
    // Events
    event SharesMinted(address indexed recipient, uint256 shares, uint256 amount);
    event SharesBurned(address indexed account, uint256 shares, uint256 amount);
    event RebaseExecuted(uint256 totalSupplyBefore, uint256 totalSupplyAfter, uint256 sharePrice);
    event StakingVaultUpdated(address indexed newVault);
    event MaxSupplyUpdated(uint256 newMaxSupply);
    event TransfersPaused();
    event TransfersUnpaused();

    // Errors
    error NotStakingVault();
    error TransfersPaused();
    error ExceedsMaxSupply();
    error InvalidRebaseAmount();
    error ZeroShares();
    error InsufficientShares();

    // State Variables Getters
    function stakingVault() external view returns (address);
    function totalShares() external view returns (uint256);
    function sharesOf(address account) external view returns (uint256);
    function sharePrice() external view returns (uint256);
    function maxTotalSupply() external view returns (uint256);
    function transfersPaused() external view returns (bool);

    // Core Functions
    function mint(address recipient, uint256 shares) external returns (uint256 amount);
    function burn(address account, uint256 shares) external returns (uint256 amount);
    function rebase(uint256 newTotalValue) external;
    
    // Conversion Functions
    function getSharesByAmount(uint256 amount) external view returns (uint256);
    function getAmountByShares(uint256 shares) external view returns (uint256);
    
    // Admin Functions
    function setStakingVault(address newVault) external;
    function setMaxTotalSupply(uint256 newMaxSupply) external;
    function pauseTransfers() external;
    function unpauseTransfers() external;
    
    // ERC20 Overrides with Shares
    function transferShares(address recipient, uint256 shares) external returns (uint256 amount);
    function transferSharesFrom(address sender, address recipient, uint256 shares) external returns (uint256 amount);
}