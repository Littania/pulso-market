// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import "./PulsoMarket.sol";

/// @title PulsoFactory - Creates and manages prediction markets
/// @notice Production-ready factory for PulsoMarket V5
contract PulsoFactory {

    // ============ STATE ============

    address public owner;
    address public oracle;
    IERC20 public immutable usdc;

    address[] public markets;
    mapping(address => bool) public isMarket;
    mapping(address => bool) public isCreator;

    address public treasury;

    uint256 public minLiquidity = 10 * 1e6; // 10 USDC
    uint256 public virtualMultiplier = 10;  // Virtual liquidity multiplier

    bool public paused;

    // ============ EVENTS ============

    event MarketCreated(
        address indexed market,
        string question,
        string category,
        uint256 endTime,
        uint256 initialLiquidity,
        uint256 virtualLiquidity,
        address indexed creator
    );

    event OracleUpdated(address indexed oldOracle, address indexed newOracle);
    event CreatorAdded(address indexed creator);
    event CreatorRemoved(address indexed creator);
    event OwnerTransferred(address indexed oldOwner, address indexed newOwner);
    event TreasuryUpdated(address indexed newTreasury);
    event FeesWithdrawn(address indexed market, uint256 amount);

    // ============ MODIFIERS ============

    modifier onlyOwner() {
        require(msg.sender == owner, "Only owner");
        _;
    }

    modifier notPaused() {
        require(!paused, "Factory paused");
        _;
    }

    // ============ CONSTRUCTOR ============

    constructor(address _usdc, address _oracle) {
        require(_usdc != address(0), "Invalid USDC");
        require(_oracle != address(0), "Invalid oracle");

        owner = msg.sender;
        oracle = _oracle;
        usdc = IERC20(_usdc);
        treasury = msg.sender;

        isCreator[msg.sender] = true;
    }

    // ============ MARKET CREATION ============

    function createMarket(
        string calldata question,
        string calldata category,
        uint256 endTime,
        uint256 initialLiquidity
    ) external notPaused returns (address marketAddress) {

        require(isCreator[msg.sender] || msg.sender == owner, "Not authorized");
        require(bytes(question).length > 0, "Empty question");
        require(bytes(question).length <= 500, "Question too long");
        require(endTime > block.timestamp + 1 hours, "End too soon");
        require(initialLiquidity >= minLiquidity, "Below min liquidity");

        uint256 virtualLiquidity = initialLiquidity * virtualMultiplier;

        // 1. Deploy market (no liquidity yet)
        PulsoMarket market = new PulsoMarket(
            address(usdc),
            address(this),
            oracle,
            question,
            category,
            endTime,
            initialLiquidity,
            virtualLiquidity
        );

        marketAddress = address(market);

        // 2. Transfer liquidity directly to market
        require(
            usdc.transferFrom(msg.sender, marketAddress, initialLiquidity),
            "USDC transfer failed"
        );

        // 3. Initialize liquidity inside market (CRITICAL FIX)
        market.initializeLiquidity(initialLiquidity);

        // 4. Track market
        markets.push(marketAddress);
        isMarket[marketAddress] = true;

        emit MarketCreated(
            marketAddress,
            question,
            category,
            endTime,
            initialLiquidity,
            virtualLiquidity,
            msg.sender
        );

        return marketAddress;
    }

    // ============ ORACLE FUNCTIONS ============

    function resolveMarket(address market, bool _outcome) external {
    require(msg.sender == oracle || msg.sender == owner, "Not authorized");
    require(isMarket[market], "Not a Pulso market");

    if (msg.sender == oracle) {
        PulsoMarket(market).resolve(_outcome);
    } else {
        PulsoMarket(market).emergencyResolve(_outcome);
    }

    // Auto-reclaim seed + fees on resolution
    try PulsoMarket(market).reclaimSeed(treasury) {} catch {}
    try PulsoMarket(market).collectFees(treasury) {} catch {}
}

    // ============ FEE MANAGEMENT ============

    function collectFees(address market) external onlyOwner {
        require(isMarket[market], "Not a Pulso market");
        PulsoMarket(market).collectFees(treasury);
    }

    function collectAllFees() external onlyOwner {
        uint256 len = markets.length;

        for (uint256 i = 0; i < len; i++) {
            PulsoMarket m = PulsoMarket(markets[i]);

            uint256 fees = m.accumulatedFees();
            if (fees > 0) {
                m.collectFees(treasury);
                emit FeesWithdrawn(markets[i], fees);
            }
        }
    }

    // ============ ADMIN ============

    function addCreator(address creator) external onlyOwner {
        isCreator[creator] = true;
        emit CreatorAdded(creator);
    }

    function removeCreator(address creator) external onlyOwner {
        isCreator[creator] = false;
        emit CreatorRemoved(creator);
    }

    function setOracle(address _oracle) external onlyOwner {
        require(_oracle != address(0), "Invalid oracle");
        emit OracleUpdated(oracle, _oracle);
        oracle = _oracle;
    }

    function setTreasury(address _treasury) external onlyOwner {
        require(_treasury != address(0), "Invalid treasury");
        treasury = _treasury;
        emit TreasuryUpdated(_treasury);
    }

    function setMinLiquidity(uint256 _min) external onlyOwner {
        minLiquidity = _min;
    }

    function setVirtualMultiplier(uint256 _multiplier) external onlyOwner {
        require(_multiplier >= 1 && _multiplier <= 100, "1-100x");
        virtualMultiplier = _multiplier;
    }

    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "Invalid owner");
        emit OwnerTransferred(owner, newOwner);
        owner = newOwner;
    }

    // ============ VIEW FUNCTIONS ============

    function getMarketCount() external view returns (uint256) {
        return markets.length;
    }

    function getAllMarkets() external view returns (address[] memory) {
        return markets;
    }

    function getMarkets(uint256 offset, uint256 limit)
        external
        view
        returns (address[] memory result)
    {
        uint256 len = markets.length;

        if (offset >= len) return new address[](0);

        uint256 end = offset + limit;
        if (end > len) end = len;

        result = new address[](end - offset);

        for (uint256 i = offset; i < end; i++) {
            result[i - offset] = markets[i];
        }
    }
}