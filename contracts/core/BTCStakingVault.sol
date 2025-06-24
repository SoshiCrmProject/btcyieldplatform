// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts-upgradeable/security/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "../interfaces/IStakingVault.sol";
import "../interfaces/ILiquidStaking.sol";
import "../interfaces/IStrategy.sol";

/**
 * @title BTCStakingVault
 * @notice Main staking vault for BTCYield platform
 * @dev Handles staking, unstaking, yield generation, and strategy management
 */
contract BTCStakingVault is 
    Initializable,
    PausableUpgradeable,
    AccessControlUpgradeable,
    ReentrancyGuardUpgradeable,
    UUPSUpgradeable,
    IStakingVault 
{
    using SafeERC20 for IERC20;
    using Math for uint256;

    // Role definitions
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant STRATEGIST_ROLE = keccak256("STRATEGIST_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    // Constants
    uint256 private constant BASIS_POINTS = 10000;
    uint256 private constant PRECISION = 1e18;
    uint256 private constant MAX_STRATEGIES = 20;
    uint256 private constant MIN_HARVEST_INTERVAL = 3600; // 1 hour in blocks (~12s/block)
    uint256 private constant SHARE_MULTIPLIER = 1e12;

    // State variables
    IERC20 public stakingToken;
    ILiquidStaking public liquidStakingToken;
    address public treasury;
    address public insuranceFund;
    
    uint256 public totalStaked;
    uint256 public totalShares;
    uint256 public protocolFeeBps;
    uint256 public performanceFeeBps;
    uint256 public insuranceFeeBps;
    uint256 public minStakeAmount;
    uint256 public maxStakeAmount;
    uint256 public unstakeDelayBlocks;
    uint256 public lastHarvestBlock;
    uint256 public accRewardPerShare;
    
    // User data
    mapping(address => UserInfo) private userInfo;
    
    // Strategy management
    address[] public strategies;
    mapping(address => StrategyInfo) public strategyInfo;
    mapping(address => uint256) public strategyIndex;
    uint256 public totalAllocPoints;
    
    // Security
    mapping(address => bool) public emergencyWithdrawEnabled;
    uint256 public maxSlippageBps;
    
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initialize the staking vault
     * @param _stakingToken Address of the BTC token to stake
     * @param _liquidStakingToken Address of the stBTC token
     * @param _treasury Address for protocol fees
     * @param _insuranceFund Address for insurance fund
     */
    function initialize(
        address _stakingToken,
        address _liquidStakingToken,
        address _treasury,
        address _insuranceFund
    ) public initializer {
        if (_stakingToken == address(0) || _liquidStakingToken == address(0) || 
            _treasury == address(0) || _insuranceFund == address(0)) {
            revert ZeroAddress();
        }

        __Pausable_init();
        __AccessControl_init();
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();

        stakingToken = IERC20(_stakingToken);
        liquidStakingToken = ILiquidStaking(_liquidStakingToken);
        treasury = _treasury;
        insuranceFund = _insuranceFund;

        // Set default parameters
        protocolFeeBps = 200; // 2%
        performanceFeeBps = 2000; // 20%
        insuranceFeeBps = 50; // 0.5%
        minStakeAmount = 1e6; // 0.01 BTC (in satoshis)
        maxStakeAmount = 1e11; // 1000 BTC (in satoshis)
        unstakeDelayBlocks = 50400; // ~7 days
        maxSlippageBps = 100; // 1%

        // Setup roles
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);
        _grantRole(STRATEGIST_ROLE, msg.sender);
        _grantRole(GUARDIAN_ROLE, msg.sender);
        _grantRole(UPGRADER_ROLE, msg.sender);
    }

    /**
     * @notice Stake BTC tokens and receive stBTC
     * @param amount Amount of BTC to stake
     * @return shares Amount of shares minted
     */
    function stake(uint256 amount) external override nonReentrant whenNotPaused returns (uint256 shares) {
        if (amount == 0) revert ZeroAmount();
        if (amount < minStakeAmount) revert AmountTooLow();
        if (amount > maxStakeAmount) revert AmountTooHigh();

        UserInfo storage user = userInfo[msg.sender];
        
        // Calculate shares
        if (totalShares == 0) {
            shares = amount * SHARE_MULTIPLIER;
        } else {
            shares = (amount * totalShares) / totalStaked;
        }

        // Update user rewards before stake
        _updateUserRewards(msg.sender);

        // Transfer tokens from user
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);

        // Update state
        totalStaked += amount;
        totalShares += shares;
        user.stakedAmount += amount;
        user.shares += shares;
        user.lastStakeBlock = block.number;
        user.rewardDebt = (user.shares * accRewardPerShare) / PRECISION;

        // Mint liquid staking tokens
        liquidStakingToken.mint(msg.sender, shares);

        // Distribute to strategies
        _distributeToStrategies(amount);

        emit Staked(msg.sender, amount, shares);
        return shares;
    }

    /**
     * @notice Request unstaking of stBTC tokens
     * @param shares Amount of shares to unstake
     */
    function requestUnstake(uint256 shares) external override nonReentrant whenNotPaused {
        if (shares == 0) revert ZeroAmount();
        
        UserInfo storage user = userInfo[msg.sender];
        if (user.shares < shares) revert InsufficientShares();

        // Update pending rewards
        _updateUserRewards(msg.sender);

        // Set unstake request
        user.unstakeRequestBlock = block.number;
        user.unstakeRequestAmount = shares;

        emit UnstakeRequested(msg.sender, shares, block.number + unstakeDelayBlocks);
    }

    /**
     * @notice Execute unstaking after delay period
     * @return amount Amount of BTC returned
     */
    function executeUnstake() external override nonReentrant returns (uint256 amount) {
        UserInfo storage user = userInfo[msg.sender];
        
        if (user.unstakeRequestAmount == 0) revert NoUnstakeRequest();
        if (block.number < user.unstakeRequestBlock + unstakeDelayBlocks) {
            revert UnstakeDelayNotMet();
        }

        uint256 shares = user.unstakeRequestAmount;
        amount = shareToAmount(shares);

        // Burn liquid staking tokens
        liquidStakingToken.burn(msg.sender, shares);

        // Withdraw from strategies if needed
        _withdrawFromStrategies(amount);

        // Update state
        totalStaked -= amount;
        totalShares -= shares;
        user.stakedAmount -= amount;
        user.shares -= shares;
        user.unstakeRequestAmount = 0;
        user.unstakeRequestBlock = 0;
        user.rewardDebt = (user.shares * accRewardPerShare) / PRECISION;

        // Transfer tokens to user
        stakingToken.safeTransfer(msg.sender, amount);

        emit Unstaked(msg.sender, amount, shares);
        return amount;
    }

    /**
     * @notice Instant unstake with penalty (for emergencies)
     * @param shares Amount of shares to unstake
     * @return amount Amount of BTC returned after penalty
     */
    function unstake(uint256 shares) external override nonReentrant returns (uint256 amount) {
        if (shares == 0) revert ZeroAmount();
        
        UserInfo storage user = userInfo[msg.sender];
        if (user.shares < shares) revert InsufficientShares();

        // Update rewards
        _updateUserRewards(msg.sender);

        // Calculate amount with penalty (5%)
        amount = shareToAmount(shares);
        uint256 penalty = (amount * 500) / BASIS_POINTS;
        amount -= penalty;

        // Send penalty to insurance fund
        if (penalty > 0) {
            totalStaked -= penalty;
            stakingToken.safeTransfer(insuranceFund, penalty);
        }

        // Burn liquid staking tokens
        liquidStakingToken.burn(msg.sender, shares);

        // Withdraw from strategies
        _withdrawFromStrategies(amount);

        // Update state
        totalStaked -= amount;
        totalShares -= shares;
        user.stakedAmount = (user.stakedAmount * (user.shares - shares)) / user.shares;
        user.shares -= shares;
        user.rewardDebt = (user.shares * accRewardPerShare) / PRECISION;

        // Transfer tokens to user
        stakingToken.safeTransfer(msg.sender, amount);

        emit Unstaked(msg.sender, amount, shares);
        return amount;
    }

    /**
     * @notice Compound pending rewards back into stake
     */
    function compound() external override nonReentrant whenNotPaused {
        UserInfo storage user = userInfo[msg.sender];
        _updateUserRewards(msg.sender);
        
        uint256 pending = user.pendingRewards;
        if (pending == 0) return;

        user.pendingRewards = 0;

        // Calculate shares for pending rewards
        uint256 shares = (pending * totalShares) / totalStaked;
        
        // Update state
        totalStaked += pending;
        totalShares += shares;
        user.stakedAmount += pending;
        user.shares += shares;
        user.rewardDebt = (user.shares * accRewardPerShare) / PRECISION;

        // Mint liquid staking tokens
        liquidStakingToken.mint(msg.sender, shares);

        emit Compounded(msg.sender, pending, shares);
    }

    /**
     * @notice Emergency withdraw without rewards
     */
    function emergencyWithdraw() external override nonReentrant {
        if (!emergencyWithdrawEnabled[msg.sender]) revert EmergencyWithdrawNotEnabled();
        
        UserInfo storage user = userInfo[msg.sender];
        uint256 amount = user.stakedAmount;
        uint256 shares = user.shares;

        if (amount == 0) return;

        // Burn liquid staking tokens
        liquidStakingToken.burn(msg.sender, shares);

        // Reset user data
        delete userInfo[msg.sender];
        emergencyWithdrawEnabled[msg.sender] = false;

        // Withdraw from strategies
        _withdrawFromStrategies(amount);

        // Update global state
        totalStaked -= amount;
        totalShares -= shares;

        // Transfer tokens
        stakingToken.safeTransfer(msg.sender, amount);

        emit EmergencyWithdraw(msg.sender, amount);
    }

    /**
     * @notice Harvest yields from all strategies
     * @return totalYield Total yield harvested
     */
    function harvest() external override onlyRole(STRATEGIST_ROLE) returns (uint256 totalYield) {
        if (block.number < lastHarvestBlock + MIN_HARVEST_INTERVAL) {
            revert HarvestTooSoon();
        }

        lastHarvestBlock = block.number;
        uint256 balanceBefore = stakingToken.balanceOf(address(this));

        // Harvest from all active strategies
        for (uint256 i = 0; i < strategies.length; i++) {
            address strategy = strategies[i];
            if (strategyInfo[strategy].isActive) {
                try IStrategy(strategy).harvest() returns (uint256 yield) {
                    totalYield += yield;
                    emit YieldGenerated(strategy, yield);
                } catch {
                    emit StrategyHarvestFailed(strategy);
                }
            }
        }

        uint256 balanceAfter = stakingToken.balanceOf(address(this));
        totalYield = balanceAfter - balanceBefore;

        if (totalYield > 0) {
            // Calculate fees
            uint256 protocolFee = (totalYield * protocolFeeBps) / BASIS_POINTS;
            uint256 performanceFee = (totalYield * performanceFeeBps) / BASIS_POINTS;
            uint256 insuranceFee = (totalYield * insuranceFeeBps) / BASIS_POINTS;
            
            // Transfer fees
            if (protocolFee > 0) {
                stakingToken.safeTransfer(treasury, protocolFee);
            }
            if (performanceFee > 0) {
                stakingToken.safeTransfer(treasury, performanceFee);
            }
            if (insuranceFee > 0) {
                stakingToken.safeTransfer(insuranceFund, insuranceFee);
            }

            // Calculate net yield
            uint256 netYield = totalYield - protocolFee - performanceFee - insuranceFee;
            
            // Update rewards
            totalStaked += netYield;
            accRewardPerShare += (netYield * PRECISION) / totalShares;
            
            // Update liquid staking token price
            liquidStakingToken.rebase(totalStaked);

            emit RewardsDistributed(netYield, totalShares);
        }

        return totalYield;
    }

    /**
     * @notice Add a new yield strategy
     * @param strategy Address of the strategy contract
     * @param allocation Allocation in basis points
     */
    function addStrategy(
        address strategy, 
        uint256 allocation
    ) external override onlyRole(ADMIN_ROLE) {
        if (strategy == address(0)) revert ZeroAddress();
        if (strategies.length >= MAX_STRATEGIES) revert TooManyStrategies();
        if (strategyInfo[strategy].strategy != address(0)) revert StrategyAlreadyExists();
        if (allocation > BASIS_POINTS) revert InvalidAllocation();

        strategies.push(strategy);
        strategyIndex[strategy] = strategies.length - 1;
        
        strategyInfo[strategy] = StrategyInfo({
            strategy: strategy,
            allocation: allocation,
            totalDeposited: 0,
            isActive: true,
            lastHarvestBlock: block.number
        });

        totalAllocPoints += allocation;
        
        emit StrategyAdded(strategy, allocation);
    }

    /**
     * @notice Update user rewards
     * @param user Address of the user
     */
    function _updateUserRewards(address user) private {
        UserInfo storage userInfoStorage = userInfo[user];
        if (userInfoStorage.shares == 0) return;

        uint256 pending = (userInfoStorage.shares * accRewardPerShare) / PRECISION - userInfoStorage.rewardDebt;
        if (pending > 0) {
            userInfoStorage.pendingRewards += pending;
        }
    }

    /**
     * @notice Distribute funds to strategies based on allocation
     * @param amount Amount to distribute
     */
    function _distributeToStrategies(uint256 amount) private {
        if (strategies.length == 0 || totalAllocPoints == 0) return;

        for (uint256 i = 0; i < strategies.length; i++) {
            address strategy = strategies[i];
            StrategyInfo storage info = strategyInfo[strategy];
            
            if (info.isActive && info.allocation > 0) {
                uint256 strategyAmount = (amount * info.allocation) / totalAllocPoints;
                if (strategyAmount > 0) {
                    stakingToken.safeApprove(strategy, strategyAmount);
                    IStrategy(strategy).deposit(strategyAmount);
                    info.totalDeposited += strategyAmount;
                }
            }
        }
    }

    /**
     * @notice Withdraw funds from strategies
     * @param amount Amount to withdraw
     */
    function _withdrawFromStrategies(uint256 amount) private {
        uint256 contractBalance = stakingToken.balanceOf(address(this));
        
        if (contractBalance >= amount) return;
        
        uint256 needed = amount - contractBalance;
        
        // Withdraw proportionally from strategies
        for (uint256 i = 0; i < strategies.length && needed > 0; i++) {
            address strategy = strategies[i];
            StrategyInfo storage info = strategyInfo[strategy];
            
            if (info.totalDeposited > 0) {
                uint256 withdrawAmount = Math.min(needed, info.totalDeposited);
                
                try IStrategy(strategy).withdraw(withdrawAmount) returns (uint256 withdrawn) {
                    info.totalDeposited -= withdrawn;
                    needed -= withdrawn;
                } catch {
                    emit StrategyWithdrawFailed(strategy, withdrawAmount);
                }
            }
        }
        
        if (needed > 0) revert InsufficientFunds();
    }

    /**
     * @notice Calculate amount of tokens for given shares
     * @param shares Amount of shares
     * @return amount Amount of tokens
     */
    function shareToAmount(uint256 shares) public view override returns (uint256) {
        if (totalShares == 0) return 0;
        return (shares * totalStaked) / totalShares;
    }

    /**
     * @notice Calculate shares for given amount of tokens
     * @param amount Amount of tokens
     * @return shares Amount of shares
     */
    function amountToShare(uint256 amount) public view override returns (uint256) {
        if (totalStaked == 0) return amount * SHARE_MULTIPLIER;
        return (amount * totalShares) / totalStaked;
    }

    /**
     * @notice Get user information
     * @param user Address of the user
     * @return UserInfo struct
     */
    function getUserInfo(address user) external view override returns (UserInfo memory) {
        return userInfo[user];
    }

    /**
     * @notice Get pending rewards for a user
     * @param user Address of the user
     * @return pending Pending reward amount
     */
    function pendingRewards(address user) external view override returns (uint256 pending) {
        UserInfo storage userInfoStorage = userInfo[user];
        if (userInfoStorage.shares == 0) return 0;
        
        pending = userInfoStorage.pendingRewards;
        pending += (userInfoStorage.shares * accRewardPerShare) / PRECISION - userInfoStorage.rewardDebt;
        return pending;
    }

    /**
     * @notice Pause the contract
     */
    function pause() external override onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    /**
     * @notice Unpause the contract
     */
    function unpause() external override onlyRole(ADMIN_ROLE) {
        _unpause();
    }

    /**
     * @notice Authorize upgrade
     * @param newImplementation Address of new implementation
     */
    function _authorizeUpgrade(address newImplementation) internal override onlyRole(UPGRADER_ROLE) {}

    // Additional events not in interface
    event UnstakeRequested(address indexed user, uint256 shares, uint256 executeBlock);
    event Compounded(address indexed user, uint256 amount, uint256 shares);
    event StrategyHarvestFailed(address indexed strategy);
    event StrategyWithdrawFailed(address indexed strategy, uint256 amount);
    event EmergencyWithdrawNotEnabled();
    
    // Additional errors
    error NoUnstakeRequest();
    error EmergencyWithdrawNotEnabled();
    error HarvestTooSoon();
    error TooManyStrategies();
    error StrategyAlreadyExists();
    error InsufficientFunds();
}