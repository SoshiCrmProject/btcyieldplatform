// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "../interfaces/IStrategy.sol";

/**
 * @title ArbitrageStrategy
 * @notice Executes arbitrage opportunities across DEXs
 * @dev Monitors price differences and executes profitable trades
 */
contract ArbitrageStrategy is IStrategy, ReentrancyGuard, AccessControl, Pausable {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // Role definitions
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");

    // Constants
    uint256 private constant BASIS_POINTS = 10000;
    uint256 private constant PRECISION = 1e18;
    uint256 private constant MIN_PROFIT_BPS = 10; // 0.1% minimum profit
    uint256 private constant MAX_SLIPPAGE_BPS = 50; // 0.5% max slippage
    uint256 private constant GAS_RESERVE = 200000; // Gas units to reserve
    uint256 private constant COOLDOWN_PERIOD = 60; // 60 seconds between trades

    // DEX identifiers
    enum DexType { Uniswap, Sushiswap, Curve, Balancer }

    // Arbitrage route
    struct ArbitrageRoute {
        address tokenIn;
        address tokenOut;
        address[] path;
        DexType sourceDex;
        DexType targetDex;
        uint256 amountIn;
        uint256 expectedProfit;
        uint256 gasEstimate;
    }

    // DEX configuration
    struct DexConfig {
        address router;
        address factory;
        uint256 fee; // In basis points
        bool isActive;
    }

    // State variables
    address public immutable vault;
    address public immutable want; // BTC token
    address public keeper;
    uint256 public performanceFeeBps;
    uint256 public lastHarvest;
    bool public isPaused;

    // DEX configurations
    mapping(DexType => DexConfig) public dexConfigs;
    
    // Arbitrage tracking
    uint256 public totalArbitrageProfit;
    uint256 public totalGasUsed;
    uint256 public successfulArbitrages;
    uint256 public failedArbitrages;
    mapping(bytes32 => uint256) public lastExecutionTime;

    // Price oracles (simplified)
    mapping(address => mapping(address => uint256)) public priceFeeds;

    // Token whitelist for arbitrage
    mapping(address => bool) public whitelistedTokens;
    address[] public tokenList;

    // Flash loan configuration
    address public flashLoanProvider;
    uint256 public flashLoanFeeBps;

    // Events
    event ArbitrageExecuted(
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 profit,
        DexType sourceDex,
        DexType targetDex
    );
    event ArbitrageFailed(bytes32 routeHash, string reason);
    event DexConfigured(DexType indexed dexType, address router, bool isActive);
    event TokenWhitelisted(address indexed token, bool whitelisted);
    event PriceUpdated(address indexed tokenA, address indexed tokenB, uint256 price);
    event FlashLoanConfigured(address provider, uint256 feeBps);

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
     * @notice Initialize the arbitrage strategy
     * @param _vault Address of the vault
     * @param _want Address of the want token (BTC)
     */
    constructor(address _vault, address _want) {
        if (_vault == address(0) || _want == address(0)) revert InvalidAmount();

        vault = _vault;
        want = _want;
        keeper = msg.sender;
        performanceFeeBps = 1000; // 10% performance fee
        lastHarvest = block.timestamp;

        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);
        _grantRole(KEEPER_ROLE, msg.sender);
        _grantRole(EXECUTOR_ROLE, _vault);

        // Whitelist BTC and major stablecoins by default
        whitelistedTokens[_want] = true;
        tokenList.push(_want);
    }

    /**
     * @notice Configure DEX for arbitrage
     * @param dexType Type of DEX
     * @param router Router address
     * @param factory Factory address
     * @param fee Trading fee in basis points
     */
    function configureDex(
        DexType dexType,
        address router,
        address factory,
        uint256 fee
    ) external onlyRole(ADMIN_ROLE) {
        if (router == address(0) || factory == address(0)) revert InvalidAmount();
        
        dexConfigs[dexType] = DexConfig({
            router: router,
            factory: factory,
            fee: fee,
            isActive: true
        });

        emit DexConfigured(dexType, router, true);
    }

    /**
     * @notice Whitelist token for arbitrage
     * @param token Token address
     * @param whitelist Whether to whitelist
     */
    function whitelistToken(address token, bool whitelist) external onlyRole(ADMIN_ROLE) {
        whitelistedTokens[token] = whitelist;
        
        if (whitelist && !_isInTokenList(token)) {
            tokenList.push(token);
        }
        
        emit TokenWhitelisted(token, whitelist);
    }

    /**
     * @notice Find arbitrage opportunity
     * @return route Best arbitrage route found
     */
    function findArbitrage() public view returns (ArbitrageRoute memory route) {
        uint256 bestProfit = 0;
        
        // Check all token pairs
        for (uint256 i = 0; i < tokenList.length; i++) {
            for (uint256 j = 0; j < tokenList.length; j++) {
                if (i == j) continue;
                
                address tokenA = tokenList[i];
                address tokenB = tokenList[j];
                
                // Check arbitrage between all active DEX pairs
                for (uint256 k = 0; k < uint256(type(DexType).max) + 1; k++) {
                    for (uint256 l = k + 1; l < uint256(type(DexType).max) + 1; l++) {
                        DexType dex1 = DexType(k);
                        DexType dex2 = DexType(l);
                        
                        if (!dexConfigs[dex1].isActive || !dexConfigs[dex2].isActive) {
                            continue;
                        }
                        
                        // Calculate potential profit
                        uint256 testAmount = _getOptimalTradeAmount(tokenA, tokenB);
                        uint256 profit = _calculateArbitrageProfit(
                            tokenA,
                            tokenB,
                            testAmount,
                            dex1,
                            dex2
                        );
                        
                        if (profit > bestProfit) {
                            bestProfit = profit;
                            route = ArbitrageRoute({
                                tokenIn: tokenA,
                                tokenOut: tokenB,
                                path: _buildPath(tokenA, tokenB),
                                sourceDex: dex1,
                                targetDex: dex2,
                                amountIn: testAmount,
                                expectedProfit: profit,
                                gasEstimate: GAS_RESERVE
                            });
                        }
                    }
                }
            }
        }
    }

    /**
     * @notice Execute arbitrage
     * @param route Arbitrage route to execute
     * @return profit Actual profit earned
     */
    function executeArbitrage(ArbitrageRoute memory route) 
        external 
        onlyKeeper 
        whenNotPaused 
        nonReentrant 
        returns (uint256 profit) 
    {
        // Validate route
        bytes32 routeHash = _getRouteHash(route);
        if (block.timestamp < lastExecutionTime[routeHash] + COOLDOWN_PERIOD) {
            revert HarvestFailed();
        }
        
        // Check profitability including gas
        uint256 gasCost = tx.gasprice * route.gasEstimate;
        if (route.expectedProfit <= gasCost) {
            revert InvalidAmount();
        }

        lastExecutionTime[routeHash] = block.timestamp;

        try this._executeArbitrageInternal(route) returns (uint256 actualProfit) {
            profit = actualProfit;
            
            if (profit > 0) {
                totalArbitrageProfit += profit;
                successfulArbitrages++;
                
                // Take performance fee
                if (performanceFeeBps > 0) {
                    uint256 fee = (profit * performanceFeeBps) / BASIS_POINTS;
                    IERC20(want).safeTransfer(vault, fee);
                    profit -= fee;
                }
                
                emit ArbitrageExecuted(
                    route.tokenIn,
                    route.tokenOut,
                    profit,
                    route.sourceDex,
                    route.targetDex
                );
            }
        } catch Error(string memory reason) {
            failedArbitrages++;
            emit ArbitrageFailed(routeHash, reason);
        }

        totalGasUsed += gasleft();
        return profit;
    }

    /**
     * @notice Internal arbitrage execution
     * @param route Arbitrage route
     * @return profit Profit earned
     */
    function _executeArbitrageInternal(ArbitrageRoute memory route) 
        external 
        returns (uint256 profit) 
    {
        require(msg.sender == address(this), "Only self");
        
        uint256 balanceBefore = IERC20(route.tokenIn).balanceOf(address(this));
        
        // Execute trades
        // 1. Trade on source DEX
        uint256 amountOut = _executeTrade(
            route.tokenIn,
            route.tokenOut,
            route.amountIn,
            route.sourceDex
        );
        
        // 2. Trade back on target DEX
        uint256 amountBack = _executeTrade(
            route.tokenOut,
            route.tokenIn,
            amountOut,
            route.targetDex
        );
        
        uint256 balanceAfter = IERC20(route.tokenIn).balanceOf(address(this));
        
        if (balanceAfter > balanceBefore) {
            profit = balanceAfter - balanceBefore;
        }
    }

    /**
     * @notice Deposit is disabled for arbitrage strategy
     */
    function deposit(uint256) external pure override returns (uint256) {
        revert InvalidAmount();
    }

    /**
     * @notice Withdraw funds
     * @param amount Amount to withdraw
     * @return withdrawn Amount withdrawn
     */
    function withdraw(uint256 amount) external override onlyVault returns (uint256 withdrawn) {
        uint256 balance = IERC20(want).balanceOf(address(this));
        withdrawn = Math.min(amount, balance);
        
        if (withdrawn > 0) {
            IERC20(want).safeTransfer(vault, withdrawn);
        }
        
        emit Withdrawn(withdrawn);
    }

    /**
     * @notice Harvest yields
     * @return yield Amount harvested
     */
    function harvest() external override onlyKeeper whenNotPaused returns (uint256 yield) {
        // Find and execute best arbitrage opportunity
        ArbitrageRoute memory route = findArbitrage();
        
        if (route.expectedProfit > 0) {
            yield = this.executeArbitrage(route);
        }
        
        lastHarvest = block.timestamp;
        emit Harvested(yield);
        return yield;
    }

    /**
     * @notice Compound is not applicable for arbitrage
     */
    function compound() external pure override returns (uint256) {
        return 0;
    }

    /**
     * @notice Update price feed
     * @param tokenA First token
     * @param tokenB Second token
     * @param price Price of tokenA in terms of tokenB
     */
    function updatePrice(
        address tokenA,
        address tokenB,
        uint256 price
    ) external onlyKeeper {
        priceFeeds[tokenA][tokenB] = price;
        priceFeeds[tokenB][tokenA] = PRECISION * PRECISION / price; // Inverse price
        
        emit PriceUpdated(tokenA, tokenB, price);
    }

    /**
     * @notice Configure flash loan provider
     * @param provider Flash loan provider address
     * @param feeBps Fee in basis points
     */
    function configureFlashLoan(
        address provider,
        uint256 feeBps
    ) external onlyRole(ADMIN_ROLE) {
        flashLoanProvider = provider;
        flashLoanFeeBps = feeBps;
        
        emit FlashLoanConfigured(provider, feeBps);
    }

    /**
     * @notice Calculate arbitrage profit
     * @param tokenIn Input token
     * @param tokenOut Output token
     * @param amountIn Input amount
     * @param sourceDex Source DEX
     * @param targetDex Target DEX
     * @return profit Expected profit
     */
    function _calculateArbitrageProfit(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        DexType sourceDex,
        DexType targetDex
    ) private view returns (uint256 profit) {
        // Get output from source DEX
        uint256 amountOut = _getAmountOut(tokenIn, tokenOut, amountIn, sourceDex);
        
        // Get amount back from target DEX
        uint256 amountBack = _getAmountOut(tokenOut, tokenIn, amountOut, targetDex);
        
        // Calculate profit considering fees
        if (amountBack > amountIn) {
            uint256 grossProfit = amountBack - amountIn;
            uint256 tradingFees = (amountIn * (dexConfigs[sourceDex].fee + dexConfigs[targetDex].fee)) / BASIS_POINTS;
            
            if (grossProfit > tradingFees) {
                profit = grossProfit - tradingFees;
                
                // Check minimum profit threshold
                if (profit * BASIS_POINTS / amountIn < MIN_PROFIT_BPS) {
                    profit = 0;
                }
            }
        }
    }

    /**
     * @notice Get optimal trade amount
     * @param tokenA First token
     * @param tokenB Second token
     * @return Optimal amount to trade
     */
    function _getOptimalTradeAmount(
        address tokenA,
        address tokenB
    ) private view returns (uint256) {
        // Simplified: return a percentage of available balance
        uint256 balance = IERC20(tokenA).balanceOf(address(this));
        return balance * 5000 / BASIS_POINTS; // 50% of balance
    }

    /**
     * @notice Execute trade on DEX
     * @param tokenIn Input token
     * @param tokenOut Output token
     * @param amountIn Input amount
     * @param dex DEX to use
     * @return amountOut Output amount
     */
    function _executeTrade(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        DexType dex
    ) private returns (uint256 amountOut) {
        // This would integrate with actual DEX routers
        // Placeholder implementation
        amountOut = _getAmountOut(tokenIn, tokenOut, amountIn, dex);
        
        // In production, this would call the actual DEX router
        // For example:
        // IUniswapRouter(dexConfigs[dex].router).swapExactTokensForTokens(...)
    }

    /**
     * @notice Get output amount from DEX
     * @param tokenIn Input token
     * @param tokenOut Output token
     * @param amountIn Input amount
     * @param dex DEX type
     * @return Output amount
     */
    function _getAmountOut(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        DexType dex
    ) private view returns (uint256) {
        // This would query actual DEX for quotes
        // Simplified using price feeds
        uint256 price = priceFeeds[tokenIn][tokenOut];
        if (price == 0) return 0;
        
        uint256 amountOut = (amountIn * price) / PRECISION;
        uint256 fee = (amountOut * dexConfigs[dex].fee) / BASIS_POINTS;
        
        return amountOut - fee;
    }

    /**
     * @notice Build trading path
     * @param tokenA Start token
     * @param tokenB End token
     * @return path Trading path
     */
    function _buildPath(
        address tokenA,
        address tokenB
    ) private pure returns (address[] memory path) {
        path = new address[](2);
        path[0] = tokenA;
        path[1] = tokenB;
    }

    /**
     * @notice Get route hash
     * @param route Arbitrage route
     * @return Route hash
     */
    function _getRouteHash(ArbitrageRoute memory route) private pure returns (bytes32) {
        return keccak256(abi.encode(
            route.tokenIn,
            route.tokenOut,
            route.sourceDex,
            route.targetDex
        ));
    }

    /**
     * @notice Check if token is in list
     * @param token Token to check
     * @return Whether token is in list
     */
    function _isInTokenList(address token) private view returns (bool) {
        for (uint256 i = 0; i < tokenList.length; i++) {
            if (tokenList[i] == token) return true;
        }
        return false;
    }

    // View functions implementation
    function balanceOf() external view override returns (uint256) {
        return IERC20(want).balanceOf(address(this));
    }

    function balanceOfWant() external view override returns (uint256) {
        return IERC20(want).balanceOf(address(this));
    }

    function balanceOfPool() external pure override returns (uint256) {
        return 0; // No pool for arbitrage
    }

    function estimatedTotalAssets() external view override returns (uint256) {
        return IERC20(want).balanceOf(address(this));
    }

    function pendingRewards() external pure override returns (uint256) {
        return 0; // No pending rewards for arbitrage
    }

    function apr() external view override returns (uint256) {
        if (totalArbitrageProfit == 0) return 0;
        
        uint256 timeSinceStart = block.timestamp - lastHarvest;
        if (timeSinceStart == 0) return 0;
        
        uint256 annualizedProfit = (totalArbitrageProfit * 365 days) / timeSinceStart;
        uint256 totalAssets = IERC20(want).balanceOf(address(this));
        
        if (totalAssets == 0) return 0;
        
        return (annualizedProfit * BASIS_POINTS) / totalAssets;
    }

    function apy() external view override returns (uint256) {
        return this.apr(); // Simplified, no compounding for arbitrage
    }

    // Emergency and admin functions
    function emergencyWithdraw() external override onlyRole(ADMIN_ROLE) returns (uint256 amount) {
        isPaused = true;
        amount = IERC20(want).balanceOf(address(this));
        
        if (amount > 0) {
            IERC20(want).safeTransfer(vault, amount);
        }
        
        emit EmergencyWithdrawn(amount);
    }

    function setPerformanceFee(uint256 feeBps) external override onlyRole(ADMIN_ROLE) {
        if (feeBps > 3000) revert InvalidFee();
        performanceFeeBps = feeBps;
        emit PerformanceFeeUpdated(feeBps);
    }

    function setVault(address) external pure override {
        revert InvalidAmount(); // Vault cannot be changed
    }

    function setKeeper(address newKeeper) external override onlyRole(ADMIN_ROLE) {
        if (newKeeper == address(0)) revert InvalidAmount();
        keeper = newKeeper;
        grantRole(KEEPER_ROLE, newKeeper);
        emit KeeperUpdated(newKeeper);
    }

    function pause() external override onlyRole(ADMIN_ROLE) {
        isPaused = true;
        _pause();
    }

    function unpause() external override onlyRole(ADMIN_ROLE) {
        isPaused = false;
        _unpause();
    }

    function sweep(address token) external override onlyRole(ADMIN_ROLE) {
        if (token == want) revert InvalidAmount();
        
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance > 0) {
            IERC20(token).safeTransfer(vault, balance);
        }
    }

    function migrate(address) external pure override {
        revert InvalidAmount(); // Migration not supported
    }
}