// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// ─────────────────────────────────────────────
// IMPORTS
// ─────────────────────────────────────────────
import "@openzeppelin/contracts/utils/math/Math.sol";

interface IERC20 {
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

abstract contract ReentrancyGuard {
    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;
    uint256 private _status = _NOT_ENTERED;

    modifier nonReentrant() {
        require(_status != _ENTERED, "Reentrancy");
        _status = _ENTERED;
        _;
        _status = _NOT_ENTERED;
    }
}

// ─────────────────────────────────────────────
// PULSO MARKET V6 — Price-Based Minting
// ─────────────────────────────────────────────
//
// DESIGN: No pool shares. No CPMM swaps. No value leakage.
//
// Price is determined by the RATIO of outstanding shares:
//   priceYes = noShares / (yesShares + noShares)
//   priceNo  = yesShares / (yesShares + noShares)
//
// BUY:  User pays USDC → receives shares at current price
//       shares = usdcAmount / currentPrice
//       Price moves AFTER minting (new shares change the ratio)
//
// SELL: User returns shares → receives USDC at current price
//       usdcOut = shares * currentPrice
//       Price moves AFTER burning (fewer shares change the ratio)
//
// SOLVENCY:
//   The contract holds USDC equal to what users paid in (minus fees).
//   On resolution, winning shares get proportional share of the pool.
//   payout = userWinningShares / totalWinningShares * totalUSDC
//
// This means:
//   - If you buy YES at 50¢ and YES wins, you get ~$1 per share (2x)
//   - If you buy YES at 50¢ and NO wins, you get $0
//   - Buying both sides doesn't create free money
//   - All USDC in the contract is always accounted for
//
// ─────────────────────────────────────────────

contract PulsoMarket is ReentrancyGuard {

    // ─────────────────────────────────────────
    // CONFIG
    // ─────────────────────────────────────────
    uint256 public constant BPS = 10000;
    uint256 public constant FEE_BPS = 150; // 1.5%
    uint256 public constant PRECISION = 1e6;
    uint256 public constant MIN_PRICE = 1000;      // 0.1¢ floor
    uint256 public constant MAX_PRICE = 999000;     // 99.9¢ ceiling

    IERC20 public immutable usdc;
    address public immutable factory;
    address public immutable oracle;

    // ─────────────────────────────────────────
    // MARKET DATA
    // ─────────────────────────────────────────
    string public question;
    string public category;
    uint256 public immutable endTime;
    uint256 public immutable createdAt;

    enum State { ACTIVE, PAUSED, RESOLVED }
    State public state;
    bool public outcome;
    bool public initialized;

    // ─────────────────────────────────────────
    // SHARE TRACKING
    // ─────────────────────────────────────────
    uint256 public totalYesShares;  // Total YES shares outstanding
    uint256 public totalNoShares;   // Total NO shares outstanding

    // Liquidity depth: virtual shares that dampen price movement
    // These are NOT real shares — they just make the price curve flatter
    // Higher = less price impact per trade (better UX)
    uint256 public immutable liquidityDepth;

    // ─────────────────────────────────────────
    // FINANCIAL TRACKING
    // ─────────────────────────────────────────
    uint256 public totalUsdcPool;    // USDC from traders (available for payouts)
    uint256 public seedReserve;      // Market creator's deposit (returned after resolution)
    uint256 public accumulatedFees;  // Fees collected (withdrawable by factory)
    uint256 public totalVolume;      // Lifetime volume

    // ─────────────────────────────────────────
    // USER POSITIONS
    // ─────────────────────────────────────────
    struct Position {
        uint256 yes;
        uint256 no;
        uint256 yesAvgCost;  // Average cost basis (PRECISION scale)
        uint256 noAvgCost;   // Average cost basis (PRECISION scale)
    }

    mapping(address => Position) public positions;

    // ─────────────────────────────────────────
    // EVENTS
    // ─────────────────────────────────────────
    event Buy(address indexed user, bool isYes, uint256 usdcIn, uint256 sharesOut, uint256 price);
    event Sell(address indexed user, bool isYes, uint256 sharesIn, uint256 usdcOut, uint256 price);
    event Resolve(bool outcome);
    event Claim(address indexed user, uint256 payout);
    event FeesCollected(uint256 amount);

    // ─────────────────────────────────────────
    // MODIFIERS
    // ─────────────────────────────────────────
    modifier onlyFactory() {
        require(msg.sender == factory, "factory only");
        _;
    }

    modifier onlyActive() {
        require(initialized, "not initialized");
        require(state == State.ACTIVE, "not active");
        require(block.timestamp < endTime, "ended");
        _;
    }

    modifier onlyResolved() {
        require(state == State.RESOLVED, "not resolved");
        _;
    }

    // ─────────────────────────────────────────
    // CONSTRUCTOR
    // ─────────────────────────────────────────
    // initialLiquidity: USDC seed (reserve for early sells)
    // virtualLiquidity: sets liquidityDepth for price dampening

    constructor(
        address _usdc,
        address _factory,
        address _oracle,
        string memory _question,
        string memory _category,
        uint256 _endTime,
        uint256 _initialLiquidity,
        uint256 _virtualLiquidity
    ) {
        require(_endTime > block.timestamp, "bad time");
        require(_initialLiquidity >= 10 * PRECISION, "min 10 USDC");

        usdc = IERC20(_usdc);
        factory = _factory;
        oracle = _oracle;

        question = _question;
        category = _category;
        endTime = _endTime;
        createdAt = block.timestamp;

        // NO initial shares — only real buyers get shares
        totalYesShares = 0;
        totalNoShares = 0;

        // Liquidity depth dampens price impact (virtual, not real shares)
        liquidityDepth = _virtualLiquidity;

        // Seed USDC is the market creator's deposit
        // It backs early sell orders but is NOT part of winner payouts
        // It gets returned to treasury after resolution
        seedReserve = _initialLiquidity;
        totalUsdcPool = 0;  // Trader pool starts empty

        state = State.ACTIVE;
    }

    // ─────────────────────────────────────────
    // INITIALIZATION
    // ─────────────────────────────────────────
    function initializeLiquidity(uint256 amount) external {
        require(msg.sender == factory, "only factory");
        require(!initialized, "already initialized");
        require(usdc.balanceOf(address(this)) >= amount, "liquidity missing");
        initialized = true;
    }

    // ═════════════════════════════════════════
    // PRICE CALCULATION
    // ═════════════════════════════════════════
    // Price = own shares / total shares
    // More YES shares = higher YES price (more demand = higher price)
    // More NO shares = higher NO price
    // This matches user expectations: buying pushes price UP

    function getPriceYes() public view returns (uint256) {
        uint256 yesTotal = totalYesShares + liquidityDepth;
        uint256 noTotal = totalNoShares + liquidityDepth;
        uint256 total = yesTotal + noTotal;
        if (total == 0) return 500000; // 50¢
        uint256 price = (yesTotal * PRECISION) / total;
        if (price < MIN_PRICE) return MIN_PRICE;
        if (price > MAX_PRICE) return MAX_PRICE;
        return price;
    }

    function getPriceNo() public view returns (uint256) {
        uint256 yesTotal = totalYesShares + liquidityDepth;
        uint256 noTotal = totalNoShares + liquidityDepth;
        uint256 total = yesTotal + noTotal;
        if (total == 0) return 500000; // 50¢
        uint256 price = (noTotal * PRECISION) / total;
        if (price < MIN_PRICE) return MIN_PRICE;
        if (price > MAX_PRICE) return MAX_PRICE;
        return price;
    }

    // ═════════════════════════════════════════
    // BUY SHARES
    // ═════════════════════════════════════════
    // User pays USDC, receives shares at current price.
    // shares = netUSDC / price
    // After minting, the price moves because the ratio changed.

    function buyShares(bool isYes, uint256 usdcAmount, uint256 minOut)
        external nonReentrant onlyActive returns (uint256 sharesOut)
    {
        require(usdcAmount > 0, "zero");
        require(usdc.transferFrom(msg.sender, address(this), usdcAmount), "transfer fail");

        uint256 fee = (usdcAmount * FEE_BPS) / BPS;
        uint256 net = usdcAmount - fee;

        accumulatedFees += fee;
        totalUsdcPool += net;
        totalVolume += usdcAmount;

        // Get current price BEFORE minting
        uint256 price;
        if (isYes) {
            price = getPriceYes();
        } else {
            price = getPriceNo();
        }

        // Calculate shares: net USDC / price per share
        // shares = net * PRECISION / price
        sharesOut = (net * PRECISION) / price;
        require(sharesOut > 0, "shares zero");
        require(sharesOut >= minOut, "slippage");

        // Mint shares (only the side user is buying)
        if (isYes) {
            totalYesShares += sharesOut;
            positions[msg.sender].yes += sharesOut;
            // Update average cost
            positions[msg.sender].yesAvgCost = _updateAvgCost(
                positions[msg.sender].yesAvgCost,
                positions[msg.sender].yes - sharesOut,
                sharesOut,
                price
            );
        } else {
            totalNoShares += sharesOut;
            positions[msg.sender].no += sharesOut;
            positions[msg.sender].noAvgCost = _updateAvgCost(
                positions[msg.sender].noAvgCost,
                positions[msg.sender].no - sharesOut,
                sharesOut,
                price
            );
        }

        emit Buy(msg.sender, isYes, usdcAmount, sharesOut, price);
    }

    // ═════════════════════════════════════════
    // SELL SHARES
    // ═════════════════════════════════════════
    // User returns shares, receives USDC at current price.
    // usdcOut = shares * price
    // After burning, price moves because ratio changed.

    function sellShares(bool isYes, uint256 amount, uint256 minUsdc)
        external nonReentrant onlyActive returns (uint256 usdcOut)
    {
        require(amount > 0, "zero");
        Position storage p = positions[msg.sender];

        // Get current price BEFORE burning
        uint256 price;
        if (isYes) {
            require(p.yes >= amount, "insufficient YES");
            price = getPriceYes();
            p.yes -= amount;
            totalYesShares -= amount;
        } else {
            require(p.no >= amount, "insufficient NO");
            price = getPriceNo();
            p.no -= amount;
            totalNoShares -= amount;
        }

        // Calculate USDC out: shares * price / PRECISION
        uint256 gross = Math.mulDiv(amount, price, PRECISION);

        uint256 fee = Math.mulDiv(gross, FEE_BPS, BPS);
        usdcOut = gross - fee;

        accumulatedFees += fee;
        totalVolume += gross;

        // Deduct the full gross from pool/seed.  The fee portion stays
        // in the contract as accumulatedFees; only usdcOut is transferred.
        if (gross <= totalUsdcPool) {
            totalUsdcPool -= gross;
        } else {
            // Trader pool insufficient — dip into seed reserve
            uint256 fromPool = totalUsdcPool;
            uint256 fromSeed = gross - fromPool;
            require(fromSeed <= seedReserve, "insufficient liquidity");
            totalUsdcPool = 0;
            seedReserve -= fromSeed;
        }

        require(usdcOut >= minUsdc, "slippage");
        require(usdc.transfer(msg.sender, usdcOut), "transfer fail");

        emit Sell(msg.sender, isYes, amount, usdcOut, price);
    }

    // ═════════════════════════════════════════
    // RESOLUTION
    // ═════════════════════════════════════════

    function resolve(bool _outcome) external {
        require(msg.sender == oracle || msg.sender == factory, "not authorized");
        require(state == State.ACTIVE, "not active");
        require(block.timestamp >= endTime, "not ended");
        state = State.RESOLVED;
        outcome = _outcome;
        emit Resolve(_outcome);
    }

    function emergencyResolve(bool _outcome) external onlyFactory {
        state = State.RESOLVED;
        outcome = _outcome;
        emit Resolve(_outcome);
    }

    // ═════════════════════════════════════════
    // CLAIM WINNINGS
    // ═════════════════════════════════════════
    // After resolution, winning side splits the TRADER POOL
    // proportionally to their share holdings.
    // Seed reserve is NOT included — it goes back to treasury.
    //
    // payout = (userShares / totalWinningShares) * totalUsdcPool
    //
    // This guarantees solvency: total payouts = totalUsdcPool exactly.

    function claimWinnings() external nonReentrant onlyResolved {
        Position storage p = positions[msg.sender];

        uint256 userShares;
        uint256 winningTotal;

        if (outcome) {
            userShares = p.yes;
            require(userShares > 0, "nothing to claim");
            winningTotal = totalYesShares;
            p.yes = 0;
            // Clear losing side too
            if (p.no > 0) {
                totalNoShares -= p.no;
                p.no = 0;
            }
            totalYesShares -= userShares;
        } else {
            userShares = p.no;
            require(userShares > 0, "nothing to claim");
            winningTotal = totalNoShares;
            p.no = 0;
            // Clear losing side
            if (p.yes > 0) {
                totalYesShares -= p.yes;
                p.yes = 0;
            }
            totalNoShares -= userShares;
        }

        // Proportional payout from TRADER pool only (not seed)
        uint256 payout = (userShares * totalUsdcPool) / winningTotal;

        // Safety cap
        uint256 available = usdc.balanceOf(address(this)) - accumulatedFees - seedReserve;
        if (payout > available) payout = available;
        if (payout > totalUsdcPool) payout = totalUsdcPool;

        totalUsdcPool -= payout;

        require(usdc.transfer(msg.sender, payout), "transfer fail");
        emit Claim(msg.sender, payout);
    }

    // ═════════════════════════════════════════
    // INTERNAL HELPERS
    // ═════════════════════════════════════════

    function _updateAvgCost(
        uint256 oldAvg, uint256 oldShares, uint256 newShares, uint256 newPrice
    ) internal pure returns (uint256) {
        if (oldShares == 0) return newPrice;
        return ((oldAvg * oldShares) + (newPrice * newShares)) / (oldShares + newShares);
    }

    // ═════════════════════════════════════════
    // ADMIN
    // ═════════════════════════════════════════

    function pause() external onlyFactory {
        state = State.PAUSED;
    }

    function unpause() external onlyFactory {
        state = State.ACTIVE;
    }

    function collectFees(address to) external onlyFactory {
        uint256 f = accumulatedFees;
        require(f > 0, "no fees");
        accumulatedFees = 0;
        require(usdc.transfer(to, f), "transfer fail");
        emit FeesCollected(f);
    }

    // Reclaim seed liquidity after resolution
    // Returns the market creator's deposit to treasury
    // Can be called anytime after resolution (doesn't need all claims done)
    function reclaimSeed(address to) external onlyFactory onlyResolved {
        uint256 seed = seedReserve;
        require(seed > 0, "no seed to reclaim");
        seedReserve = 0;
        require(usdc.transfer(to, seed), "transfer fail");
    }

    // Sweep any remaining dust after all winners claimed
    function sweepRemainder(address to) external onlyFactory onlyResolved {
        uint256 winningShares = outcome ? totalYesShares : totalNoShares;
        require(winningShares == 0, "winners haven't claimed");

        uint256 remaining = totalUsdcPool;
        if (remaining > 0) {
            totalUsdcPool = 0;
            require(usdc.transfer(to, remaining), "transfer fail");
        }
    }

    // ═════════════════════════════════════════
    // VIEWS — FRONTEND COMPATIBLE
    // ═════════════════════════════════════════

    function getMarketInfo() external view returns (
        string memory, string memory, uint256, uint256, uint256, uint256, uint256, State, bool
    ) {
        return (
            question, category, endTime,
            getPriceYes(), getPriceNo(),
            totalVolume, totalUsdcPool + seedReserve,
            state, outcome
        );
    }

    function getPosition(address user) external view returns (uint256, uint256) {
        return (positions[user].yes, positions[user].no);
    }

    function estimateBuy(bool isYes, uint256 usdcAmount) external view returns (uint256) {
        if (usdcAmount == 0) return 0;
        uint256 fee = (usdcAmount * FEE_BPS) / BPS;
        uint256 net = usdcAmount - fee;
        uint256 price = isYes ? getPriceYes() : getPriceNo();
        return (net * PRECISION) / price;
    }

    function estimateSell(bool isYes, uint256 sharesAmount) external view returns (uint256) {
        if (sharesAmount == 0) return 0;
        uint256 price = isYes ? getPriceYes() : getPriceNo();
        uint256 gross = Math.mulDiv(sharesAmount, price, PRECISION);
        uint256 fee = Math.mulDiv(gross, FEE_BPS, BPS);
        return gross - fee;
    }

    function estimateBuyFull(bool isYes, uint256 usdcAmount)
        external view returns (
            uint256 sharesOut, uint256 priceBefore,
            uint256 priceAfter, uint256 priceImpact
        )
    {
        if (usdcAmount == 0) return (0, 0, 0, 0);

        uint256 fee = (usdcAmount * FEE_BPS) / BPS;
        uint256 net = usdcAmount - fee;

        priceBefore = isYes ? getPriceYes() : getPriceNo();
        sharesOut = (net * PRECISION) / priceBefore;

        // Simulate price after (same side / total)
        uint256 newYes = totalYesShares + liquidityDepth;
        uint256 newNo = totalNoShares + liquidityDepth;
        if (isYes) {
            newYes += sharesOut;
        } else {
            newNo += sharesOut;
        }
        uint256 total = newYes + newNo;
        if (isYes) {
            priceAfter = (newYes * PRECISION) / total;
        } else {
            priceAfter = (newNo * PRECISION) / total;
        }

        priceImpact = priceBefore > priceAfter
            ? priceBefore - priceAfter
            : priceAfter - priceBefore;

        // Actually: buying YES increases totalYesShares, which LOWERS yesPrice
        // So priceAfter < priceBefore for YES buys
        // The "impact" is how much price moved against the buyer
        priceImpact = priceBefore > priceAfter
            ? priceBefore - priceAfter
            : priceAfter - priceBefore;
    }

    function estimateSellFull(address user, bool isYes, uint256 amount)
        external view returns (uint256 usdcOut, uint256 priceNow)
    {
        if (amount == 0) return (0, 0);
        Position memory p = positions[user];

        if (isYes && p.yes < amount) return (0, 0);
        if (!isYes && p.no < amount) return (0, 0);

        priceNow = isYes ? getPriceYes() : getPriceNo();
        uint256 gross = Math.mulDiv(amount, priceNow, PRECISION);
        uint256 fee = Math.mulDiv(gross, FEE_BPS, BPS);
        usdcOut = gross - fee;

        if (usdcOut > totalUsdcPool) usdcOut = totalUsdcPool;
    }

    function estimateBreakEven(uint256 usdcSpent, uint256 sharesReceived)
        external pure returns (uint256)
    {
        if (sharesReceived == 0) return 0;
        return (usdcSpent * PRECISION) / sharesReceived;
    }

    function getPositionValue(address user)
        external view returns (uint256 valueIfYes, uint256 valueIfNo)
    {
        // If YES wins, user gets proportional share of pool
        if (totalYesShares > 0) {
            valueIfYes = (positions[user].yes * totalUsdcPool) / totalYesShares;
        }
        if (totalNoShares > 0) {
            valueIfNo = (positions[user].no * totalUsdcPool) / totalNoShares;
        }
    }

    function estimatePnL(uint256 shares, uint256 cost)
        external pure returns (int256 profitIfWin, int256 lossIfLose)
    {
        profitIfWin = int256(shares) - int256(cost);
        lossIfLose = -int256(cost);
    }

    function invariantHolds() external view returns (bool) {
        return usdc.balanceOf(address(this)) >= totalUsdcPool + seedReserve + accumulatedFees;
    }

    // Legacy compatibility
    function totalShareSets() external view returns (uint256) {
        return totalUsdcPool + seedReserve;
    }
}
