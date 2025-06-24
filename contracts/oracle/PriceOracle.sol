// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@chainlink/contracts/src/v0.8/interfaces/AggregatorV3Interface.sol";

/**
 * @title PriceOracle
 * @notice Multi-source price oracle with failover and validation
 * @dev Aggregates prices from Chainlink, Uniswap TWAP, and other sources
 */
contract PriceOracle is AccessControl, Pausable {
    // Role definitions
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant UPDATER_ROLE = keccak256("UPDATER_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    // Constants
    uint256 private constant PRECISION = 1e18;
    uint256 private constant MAX_PRICE_DEVIATION = 500; // 5% max deviation
    uint256 private constant PRICE_STALENESS_THRESHOLD = 3600; // 1 hour
    uint256 private constant TWAP_PERIOD = 600; // 10 minutes
    uint256 private constant MIN_SOURCES = 2; // Minimum required price sources

    // Price source types
    enum SourceType { Chainlink, UniswapV3, Curve, Manual, Pyth }

    // Price data structure
    struct PriceData {
        uint256 price;
        uint256 timestamp;
        uint256 confidence; // 0-10000 basis points
        SourceType source;
        bool isActive;
    }

    // Oracle configuration
    struct OracleConfig {
        address feed;
        SourceType sourceType;
        uint256 weight; // Weight in basis points
        uint256 heartbeat; // Expected update frequency
        uint8 decimals;
        bool isActive;
        string description;
    }

    // Token pair structure
    struct TokenPair {
        address token0;
        address token1;
        uint256 lastPrice;
        uint256 lastUpdate;
        bool isActive;
    }

    // State variables
    mapping(bytes32 => TokenPair) public tokenPairs;
    mapping(bytes32 => mapping(SourceType => PriceData)) public priceData;
    mapping(bytes32 => OracleConfig[]) public oracleConfigs;
    mapping(address => bool) public emergencyAdmins;
    
    // Circuit breaker
    mapping(bytes32 => uint256) public priceFloor;
    mapping(bytes32 => uint256) public priceCeiling;
    mapping(bytes32 => bool) public circuitBreakerActive;
    
    // Historical data
    mapping(bytes32 => uint256[]) public priceHistory;
    mapping(bytes32 => uint256) public volatilityIndex;
    
    uint256 public globalPriceStalenessThreshold;
    uint256 public maxPriceDeviation;
    bool public emergencyMode;

    // Events
    event PriceUpdated(
        address indexed token0,
        address indexed token1,
        uint256 price,
        uint256 timestamp,
        SourceType source
    );
    event OracleAdded(bytes32 indexed pairId, address oracle, SourceType sourceType);
    event OracleRemoved(bytes32 indexed pairId, address oracle);
    event CircuitBreakerTriggered(bytes32 indexed pairId, uint256 price, string reason);
    event EmergencyModeActivated(address activator);
    event PriceFloorCeilingUpdated(bytes32 indexed pairId, uint256 floor, uint256 ceiling);
    event VolatilityAlert(bytes32 indexed pairId, uint256 volatility);

    // Errors
    error InvalidPrice();
    error PriceStale();
    error InsufficientSources();
    error PriceDeviationTooHigh();
    error CircuitBreakerActive();
    error PairNotActive();
    error UnauthorizedSource();

    constructor() {
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);
        _grantRole(UPDATER_ROLE, msg.sender);
        _grantRole(GUARDIAN_ROLE, msg.sender);
        
        globalPriceStalenessThreshold = PRICE_STALENESS_THRESHOLD;
        maxPriceDeviation = MAX_PRICE_DEVIATION;
    }

    /**
     * @notice Register a new token pair
     * @param token0 First token address
     * @param token1 Second token address
     */
    function registerPair(
        address token0,
        address token1
    ) external onlyRole(ADMIN_ROLE) {
        bytes32 pairId = getPairId(token0, token1);
        
        tokenPairs[pairId] = TokenPair({
            token0: token0,
            token1: token1,
            lastPrice: 0,
            lastUpdate: 0,
            isActive: true
        });
    }

    /**
     * @notice Add oracle source for a token pair
     * @param token0 First token address
     * @param token1 Second token address
     * @param feed Oracle feed address
     * @param sourceType Type of oracle source
     * @param weight Weight for this source
     * @param heartbeat Expected update frequency
     * @param decimals Price decimals
     */
    function addOracle(
        address token0,
        address token1,
        address feed,
        SourceType sourceType,
        uint256 weight,
        uint256 heartbeat,
        uint8 decimals,
        string calldata description
    ) external onlyRole(ADMIN_ROLE) {
        bytes32 pairId = getPairId(token0, token1);
        
        oracleConfigs[pairId].push(OracleConfig({
            feed: feed,
            sourceType: sourceType,
            weight: weight,
            heartbeat: heartbeat,
            decimals: decimals,
            isActive: true,
            description: description
        }));
        
        emit OracleAdded(pairId, feed, sourceType);
    }

    /**
     * @notice Get current price for a token pair
     * @param token0 First token address
     * @param token1 Second token address
     * @return price Current price
     * @return confidence Confidence level (0-10000)
     */
    function getPrice(
        address token0,
        address token1
    ) external view returns (uint256 price, uint256 confidence) {
        bytes32 pairId = getPairId(token0, token1);
        return _getAggregatedPrice(pairId);
    }

    /**
     * @notice Get latest price with validation
     * @param token0 First token address
     * @param token1 Second token address
     * @return price Latest validated price
     */
    function getLatestPrice(
        address token0,
        address token1
    ) external view whenNotPaused returns (uint256 price) {
        bytes32 pairId = getPairId(token0, token1);
        TokenPair storage pair = tokenPairs[pairId];
        
        if (!pair.isActive) revert PairNotActive();
        if (circuitBreakerActive[pairId]) revert CircuitBreakerActive();
        
        (price,) = _getAggregatedPrice(pairId);
        
        // Validate price
        if (price == 0) revert InvalidPrice();
        if (block.timestamp - pair.lastUpdate > globalPriceStalenessThreshold) {
            revert PriceStale();
        }
        
        // Check circuit breaker
        if (priceFloor[pairId] > 0 && price < priceFloor[pairId]) {
            revert CircuitBreakerActive();
        }
        if (priceCeiling[pairId] > 0 && price > priceCeiling[pairId]) {
            revert CircuitBreakerActive();
        }
        
        return price;
    }

    /**
     * @notice Update price from authorized source
     * @param token0 First token address
     * @param token1 Second token address
     * @param price New price
     * @param source Source type
     */
    function updatePrice(
        address token0,
        address token1,
        uint256 price,
        SourceType source
    ) external onlyRole(UPDATER_ROLE) whenNotPaused {
        bytes32 pairId = getPairId(token0, token1);
        
        if (price == 0) revert InvalidPrice();
        
        // Validate price deviation
        if (tokenPairs[pairId].lastPrice > 0) {
            uint256 deviation = _calculateDeviation(
                price,
                tokenPairs[pairId].lastPrice
            );
            
            if (deviation > maxPriceDeviation) {
                _triggerCircuitBreaker(pairId, price, "High price deviation");
                revert PriceDeviationTooHigh();
            }
        }
        
        // Update price data
        priceData[pairId][source] = PriceData({
            price: price,
            timestamp: block.timestamp,
            confidence: _calculateConfidence(source, block.timestamp),
            source: source,
            isActive: true
        });
        
        // Update aggregated price
        _updateAggregatedPrice(pairId);
        
        emit PriceUpdated(token0, token1, price, block.timestamp, source);
    }

    /**
     * @notice Batch update prices
     * @param token0s Array of first tokens
     * @param token1s Array of second tokens
     * @param prices Array of prices
     * @param sources Array of sources
     */
    function batchUpdatePrices(
        address[] calldata token0s,
        address[] calldata token1s,
        uint256[] calldata prices,
        SourceType[] calldata sources
    ) external onlyRole(UPDATER_ROLE) whenNotPaused {
        require(
            token0s.length == token1s.length &&
            token0s.length == prices.length &&
            token0s.length == sources.length,
            "Length mismatch"
        );
        
        for (uint256 i = 0; i < token0s.length; i++) {
            this.updatePrice(token0s[i], token1s[i], prices[i], sources[i]);
        }
    }

    /**
     * @notice Fetch price from Chainlink
     * @param pairId Pair identifier
     * @param config Oracle configuration
     * @return price Latest price
     * @return timestamp Update timestamp
     */
    function _fetchChainlinkPrice(
        bytes32 pairId,
        OracleConfig memory config
    ) private view returns (uint256 price, uint256 timestamp) {
        try AggregatorV3Interface(config.feed).latestRoundData() returns (
            uint80,
            int256 answer,
            uint256,
            uint256 updatedAt,
            uint80
        ) {
            if (answer <= 0) revert InvalidPrice();
            
            // Convert to standard decimals
            price = uint256(answer) * PRECISION / (10 ** config.decimals);
            timestamp = updatedAt;
        } catch {
            revert InvalidPrice();
        }
    }

    /**
     * @notice Get aggregated price from multiple sources
     * @param pairId Pair identifier
     * @return price Weighted average price
     * @return confidence Overall confidence
     */
    function _getAggregatedPrice(
        bytes32 pairId
    ) private view returns (uint256 price, uint256 confidence) {
        OracleConfig[] storage configs = oracleConfigs[pairId];
        
        uint256 totalWeight = 0;
        uint256 weightedSum = 0;
        uint256 activeSourceCount = 0;
        uint256 totalConfidence = 0;
        
        for (uint256 i = 0; i < configs.length; i++) {
            if (!configs[i].isActive) continue;
            
            PriceData storage data = priceData[pairId][configs[i].sourceType];
            
            // Check staleness
            if (block.timestamp - data.timestamp <= configs[i].heartbeat * 2) {
                weightedSum += data.price * configs[i].weight;
                totalWeight += configs[i].weight;
                totalConfidence += data.confidence * configs[i].weight;
                activeSourceCount++;
            }
        }
        
        if (activeSourceCount < MIN_SOURCES) revert InsufficientSources();
        if (totalWeight == 0) revert InvalidPrice();
        
        price = weightedSum / totalWeight;
        confidence = totalConfidence / totalWeight;
    }

    /**
     * @notice Update aggregated price for a pair
     * @param pairId Pair identifier
     */
    function _updateAggregatedPrice(bytes32 pairId) private {
        (uint256 price, uint256 confidence) = _getAggregatedPrice(pairId);
        
        TokenPair storage pair = tokenPairs[pairId];
        
        // Update volatility
        _updateVolatility(pairId, price);
        
        // Update price history
        priceHistory[pairId].push(price);
        if (priceHistory[pairId].length > 100) {
            // Keep only last 100 prices
            for (uint i = 0; i < priceHistory[pairId].length - 100; i++) {
                priceHistory[pairId][i] = priceHistory[pairId][i + 1];
            }
            priceHistory[pairId].pop();
        }
        
        pair.lastPrice = price;
        pair.lastUpdate = block.timestamp;
    }

    /**
     * @notice Calculate price deviation
     * @param newPrice New price
     * @param oldPrice Old price
     * @return deviation Deviation in basis points
     */
    function _calculateDeviation(
        uint256 newPrice,
        uint256 oldPrice
    ) private pure returns (uint256 deviation) {
        if (oldPrice == 0) return 0;
        
        uint256 diff = newPrice > oldPrice ? 
            newPrice - oldPrice : oldPrice - newPrice;
            
        deviation = (diff * 10000) / oldPrice;
    }

    /**
     * @notice Calculate confidence score
     * @param source Price source
     * @param timestamp Update timestamp
     * @return confidence Confidence score (0-10000)
     */
    function _calculateConfidence(
        SourceType source,
        uint256 timestamp
    ) private view returns (uint256 confidence) {
        uint256 age = block.timestamp - timestamp;
        
        // Base confidence by source
        if (source == SourceType.Chainlink) {
            confidence = 9000; // 90%
        } else if (source == SourceType.UniswapV3) {
            confidence = 8000; // 80%
        } else if (source == SourceType.Curve) {
            confidence = 7500; // 75%
        } else if (source == SourceType.Pyth) {
            confidence = 8500; // 85%
        } else {
            confidence = 6000; // 60%
        }
        
        // Reduce confidence based on age
        if (age > 300) { // 5 minutes
            uint256 penalty = (age - 300) * 10; // 0.1% per second
            confidence = confidence > penalty ? confidence - penalty : 5000;
        }
    }

    /**
     * @notice Update volatility index
     * @param pairId Pair identifier
     * @param newPrice New price
     */
    function _updateVolatility(bytes32 pairId, uint256 newPrice) private {
        uint256[] storage history = priceHistory[pairId];
        
        if (history.length < 10) return;
        
        // Calculate standard deviation of last 10 prices
        uint256 sum = 0;
        uint256 sumSquares = 0;
        uint256 count = history.length > 10 ? 10 : history.length;
        
        for (uint256 i = history.length - count; i < history.length; i++) {
            sum += history[i];
            sumSquares += history[i] * history[i] / PRECISION;
        }
        
        uint256 mean = sum / count;
        uint256 variance = (sumSquares / count) - (mean * mean / PRECISION);
        uint256 stdDev = sqrt(variance * PRECISION);
        
        volatilityIndex[pairId] = (stdDev * 10000) / mean; // Basis points
        
        if (volatilityIndex[pairId] > 1000) { // 10% volatility
            emit VolatilityAlert(pairId, volatilityIndex[pairId]);
        }
    }

    /**
     * @notice Trigger circuit breaker
     * @param pairId Pair identifier
     * @param price Triggering price
     * @param reason Reason for trigger
     */
    function _triggerCircuitBreaker(
        bytes32 pairId,
        uint256 price,
        string memory reason
    ) private {
        circuitBreakerActive[pairId] = true;
        emit CircuitBreakerTriggered(pairId, price, reason);
    }

    /**
     * @notice Set price floor and ceiling
     * @param token0 First token
     * @param token1 Second token
     * @param floor Price floor
     * @param ceiling Price ceiling
     */
    function setPriceFloorCeiling(
        address token0,
        address token1,
        uint256 floor,
        uint256 ceiling
    ) external onlyRole(GUARDIAN_ROLE) {
        bytes32 pairId = getPairId(token0, token1);
        priceFloor[pairId] = floor;
        priceCeiling[pairId] = ceiling;
        
        emit PriceFloorCeilingUpdated(pairId, floor, ceiling);
    }

    /**
     * @notice Reset circuit breaker
     * @param token0 First token
     * @param token1 Second token
     */
    function resetCircuitBreaker(
        address token0,
        address token1
    ) external onlyRole(GUARDIAN_ROLE) {
        bytes32 pairId = getPairId(token0, token1);
        circuitBreakerActive[pairId] = false;
    }

    /**
     * @notice Activate emergency mode
     */
    function activateEmergencyMode() external onlyRole(GUARDIAN_ROLE) {
        emergencyMode = true;
        _pause();
        emit EmergencyModeActivated(msg.sender);
    }

    /**
     * @notice Deactivate emergency mode
     */
    function deactivateEmergencyMode() external onlyRole(ADMIN_ROLE) {
        emergencyMode = false;
        _unpause();
    }

    /**
     * @notice Get pair identifier
     * @param token0 First token
     * @param token1 Second token
     * @return Pair ID
     */
    function getPairId(
        address token0,
        address token1
    ) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(
            token0 < token1 ? token0 : token1,
            token0 < token1 ? token1 : token0
        ));
    }

    /**
     * @notice Get price history
     * @param token0 First token
     * @param token1 Second token
     * @return Price history array
     */
    function getPriceHistory(
        address token0,
        address token1
    ) external view returns (uint256[] memory) {
        bytes32 pairId = getPairId(token0, token1);
        return priceHistory[pairId];
    }

    /**
     * @notice Square root calculation
     * @param x Input value
     * @return y Square root
     */
    function sqrt(uint256 x) private pure returns (uint256 y) {
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }
}