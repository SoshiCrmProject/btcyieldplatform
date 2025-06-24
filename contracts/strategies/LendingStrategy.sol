// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "../interfaces/IStrategy.sol";

/**
 * @title LendingStrategy
 * @notice Strategy for lending BTC on DeFi protocols
 * @dev Integrates with Aave, Compound, and other lending protocols
 */
contract LendingStrategy is IStrategy, ReentrancyGuard, AccessControl, Pausable {
    using SafeERC20 for IERC20;

    // Role definitions
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");

    // Constants
    uint256 private constant BASIS_POINTS = 10000;
    uint256 private constant SECONDS_PER_YEAR = 365 days;
    uint256 private constant PRECISION = 1e18;
    uint256 private constant MIN_HARVEST_INTERVAL = 3600; // 1 hour
    uint256 private constant DUST_THRESHOLD = 1e4; // 0.0001 BTC
    uint256 private constant MAX_SLIPPAGE_BPS = 100; // 1%

    // State variables
    address public immutable vault;
    address public immutable want; // BTC token
    address public keeper;
    uint256 public performanceFeeBps;
    uint256 public lastHarvest;
    bool public isPaused;

    // Lending protocol integration
    address public lendingPool; // Aave/Compound pool
    address public aToken; // Interest bearing token
    address public rewardToken; // Protocol reward token
    address public router; // DEX router for swaps
    
    // Accounting
    uint256 public totalDeposited;
    uint256 public totalHarvested;
    uint256 public totalWithdrawn;

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    modifier onlyKeeper() {
        if (!hasRole(KEEPER_ROLE, msg.sender)) revert OnlyKeeper();
        _;
    }

    modifier whenNotPaused() {
        if (isPaused) revert StrategyPaused();
        _;
    }

    /**
     * @notice Initialize the lending strategy
     * @param _vault Address of the vault
     * @param _want Address of the want token (BTC)
     * @param _lendingPool Address of the lending pool
     * @param _aToken Address of the interest bearing token
     * @param _rewardToken Address of the reward token
     * @param _router Address of the DEX router
     */
    constructor(
        address _vault,
        address _want,
        address _lendingPool,
        address _aToken,
        address _rewardToken,
        address _router
    ) {
        if (_vault == address(0) || _want == address(0) || _lendingPool == address(0)) {
            revert InvalidAmount();
        }

        vault = _vault;
        want = _want;
        keeper = msg.sender;
        lendingPool = _lendingPool;
        aToken = _aToken;
        rewardToken = _rewardToken;
        router = _router;

        performanceFeeBps = 1000; // 10% performance fee
        lastHarvest = block.timestamp;

        // Setup roles
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);
        _grantRole(KEEPER_ROLE, msg.sender);
        _grantRole(KEEPER_ROLE, _vault);

        // Approve lending pool
        IERC20(_want).safeApprove(_lendingPool, type(uint256).max);
    }

    /**
     * @notice Deposit want tokens into the strategy
     * @param amount Amount to deposit
     * @return deposited Amount actually deposited
     */
    function deposit(uint256 amount) external override onlyVault whenNotPaused returns (uint256 deposited) {
        if (amount == 0) revert InvalidAmount();

        uint256 balanceBefore = IERC20(want).balanceOf(address(this));
        IERC20(want).safeTransferFrom(vault, address(this), amount);
        deposited = IERC20(want).balanceOf(address(this)) - balanceBefore;

        // Deposit to lending protocol
        _depositToLending(deposited);
        totalDeposited += deposited;

        emit Deposited(deposited);
        return deposited;
    }

    /**
     * @notice Withdraw want tokens from the strategy
     * @param amount Amount to withdraw
     * @return withdrawn Amount actually withdrawn
     */
    function withdraw(uint256 amount) external override onlyVault returns (uint256 withdrawn) {
        if (amount == 0) revert InvalidAmount();

        uint256 wantBalance = balanceOfWant();
        
        if (wantBalance < amount) {
            // Need to withdraw from lending
            uint256 toWithdraw = amount - wantBalance;
            _withdrawFromLending(toWithdraw);
        }

        // Transfer to vault
        withdrawn = Math.min(amount, IERC20(want).balanceOf(address(this)));
        IERC20(want).safeTransfer(vault, withdrawn);
        totalWithdrawn += withdrawn;

        emit Withdrawn(withdrawn);
        return withdrawn;
    }

    /**
     * @notice Harvest yields from the strategy
     * @return yield Amount of yield harvested
     */
    function harvest() external override onlyKeeper whenNotPaused returns (uint256 yield) {
        if (block.timestamp < lastHarvest + MIN_HARVEST_INTERVAL) {
            return 0;
        }

        uint256 balanceBefore = estimatedTotalAssets();

        // Claim rewards from lending protocol
        _claimRewards();

        // Swap rewards to want token
        uint256 rewardBalance = IERC20(rewardToken).balanceOf(address(this));
        if (rewardBalance > DUST_THRESHOLD) {
            _swapRewardsToWant(rewardBalance);
        }

        // Calculate yield
        uint256 balanceAfter = estimatedTotalAssets();
        if (balanceAfter > balanceBefore) {
            yield = balanceAfter - balanceBefore;

            // Take performance fee
            if (performanceFeeBps > 0) {
                uint256 fee = (yield * performanceFeeBps) / BASIS_POINTS;
                IERC20(want).safeTransfer(vault, fee);
                yield -= fee;
            }

            // Compound remaining yield
            _depositToLending(yield);
            totalHarvested += yield;
        }

        lastHarvest = block.timestamp;
        emit Harvested(yield);
        return yield;
    }

    /**
     * @notice Compound any loose want tokens
     * @return compounded Amount compounded
     */
    function compound() external override onlyKeeper whenNotPaused returns (uint256 compounded) {
        uint256 wantBalance = balanceOfWant();
        if (wantBalance > DUST_THRESHOLD) {
            _depositToLending(wantBalance);
            compounded = wantBalance;
        }
        return compounded;
    }

    /**
     * @notice Emergency withdraw all funds
     * @return amount Amount withdrawn
     */
    function emergencyWithdraw() external override onlyRole(ADMIN_ROLE) returns (uint256 amount) {
        isPaused = true;
        
        // Withdraw all from lending
        uint256 poolBalance = balanceOfPool();
        if (poolBalance > 0) {
            _withdrawFromLending(poolBalance);
        }

        // Transfer all to vault
        amount = IERC20(want).balanceOf(address(this));
        if (amount > 0) {
            IERC20(want).safeTransfer(vault, amount);
        }

        emit EmergencyWithdrawn(amount);
        return amount;
    }

    /**
     * @notice Get balance of want tokens held directly
     * @return Balance of want tokens
     */
    function balanceOfWant() public view override returns (uint256) {
        return IERC20(want).balanceOf(address(this));
    }

    /**
     * @notice Get balance of tokens in lending pool
     * @return Balance in lending pool
     */
    function balanceOfPool() public view override returns (uint256) {
        return IERC20(aToken).balanceOf(address(this));
    }

    /**
     * @notice Get total assets under management
     * @return Total assets
     */
    function estimatedTotalAssets() public view override returns (uint256) {
        return balanceOfWant() + balanceOfPool();
    }

    /**
     * @notice Get pending rewards
     * @return Pending reward amount
     */
    function pendingRewards() public view override returns (uint256) {
        // This would integrate with specific lending protocol
        // For now, return placeholder
        return 0;
    }

    /**
     * @notice Calculate current APR
     * @return Current APR in basis points
     */
    function apr() public view override returns (uint256) {
        if (totalDeposited == 0 || totalHarvested == 0) return 0;
        
        uint256 timeSinceStart = block.timestamp - lastHarvest;
        if (timeSinceStart == 0) return 0;
        
        uint256 annualizedYield = (totalHarvested * SECONDS_PER_YEAR) / timeSinceStart;
        return (annualizedYield * BASIS_POINTS) / totalDeposited;
    }

    /**
     * @notice Calculate current APY (with compounding)
     * @return Current APY in basis points
     */
    function apy() public view override returns (uint256) {
        uint256 aprValue = apr();
        if (aprValue == 0) return 0;
        
        // Simple APY calculation: (1 + APR)^1 - 1
        // For more accurate calculation, would need compounding frequency
        return aprValue + ((aprValue * aprValue) / (BASIS_POINTS * 100));
    }

    /**
     * @notice Deposit to lending protocol
     * @param amount Amount to deposit
     */
    function _depositToLending(uint256 amount) internal {
        // This would integrate with specific lending protocol
        // Example for Aave:
        // ILendingPool(lendingPool).deposit(want, amount, address(this), 0);
    }

    /**
     * @notice Withdraw from lending protocol
     * @param amount Amount to withdraw
     */
    function _withdrawFromLending(uint256 amount) internal {
        // This would integrate with specific lending protocol
        // Example for Aave:
        // ILendingPool(lendingPool).withdraw(want, amount, address(this));
    }

    /**
     * @notice Claim rewards from lending protocol
     */
    function _claimRewards() internal {
        // This would integrate with specific lending protocol
        // Example for Aave:
        // address[] memory assets = new address[](1);
        // assets[0] = aToken;
        // IRewardsController(rewardsController).claimRewards(assets, type(uint256).max, address(this));
    }

    /**
     * @notice Swap rewards to want token
     * @param amount Amount of rewards to swap
     */
    function _swapRewardsToWant(uint256 amount) internal {
        // This would integrate with DEX
        // Example for Uniswap:
        // IERC20(rewardToken).safeApprove(router, amount);
        // IRouter(router).swapExactTokensForTokens(
        //     amount,
        //     0, // Accept any amount
        //     getSwapPath(),
        //     address(this),
        //     block.timestamp
        // );
    }

    /**
     * @notice Set performance fee
     * @param feeBps New fee in basis points
     */
    function setPerformanceFee(uint256 feeBps) external override onlyRole(ADMIN_ROLE) {
        if (feeBps > 3000) revert InvalidFee(); // Max 30%
        performanceFeeBps = feeBps;
        emit PerformanceFeeUpdated(feeBps);
    }

    /**
     * @notice Set vault address
     * @param newVault New vault address
     */
    function setVault(address newVault) external override onlyRole(ADMIN_ROLE) {
        if (newVault == address(0)) revert InvalidAmount();
        // Note: In production, this would need careful migration logic
        emit VaultUpdated(newVault);
    }

    /**
     * @notice Set keeper address
     * @param newKeeper New keeper address
     */
    function setKeeper(address newKeeper) external override onlyRole(ADMIN_ROLE) {
        if (newKeeper == address(0)) revert InvalidAmount();
        keeper = newKeeper;
        grantRole(KEEPER_ROLE, newKeeper);
        emit KeeperUpdated(newKeeper);
    }

    /**
     * @notice Pause the strategy
     */
    function pause() external override onlyRole(ADMIN_ROLE) {
        isPaused = true;
        _pause();
    }

    /**
     * @notice Unpause the strategy
     */
    function unpause() external override onlyRole(ADMIN_ROLE) {
        isPaused = false;
        _unpause();
    }

    /**
     * @notice Sweep any non-want tokens
     * @param token Token to sweep
     */
    function sweep(address token) external override onlyRole(ADMIN_ROLE) {
        if (token == want || token == aToken) revert InvalidAmount();
        
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance > 0) {
            IERC20(token).safeTransfer(vault, balance);
        }
    }

    /**
     * @notice Migrate to a new strategy
     * @param newStrategy Address of new strategy
     */
    function migrate(address newStrategy) external override onlyRole(ADMIN_ROLE) {
        // Emergency withdraw all funds
        emergencyWithdraw();
        
        // In production, this would need more sophisticated migration logic
        // Including transferring positions, not just liquid funds
    }

    /**
     * @notice Get current balance
     * @return Current balance in want tokens
     */
    function balanceOf() external view override returns (uint256) {
        return estimatedTotalAssets();
    }
}