// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
/**
 * @title ChallengeMarket
 * @notice Peer-to-peer dispute/challenge market with escrow, public trading,
 *         creator fee sharing, and three-layer resolution (auto/jury/AI).
 *
 * Flow:
 *   1. Creator calls createChallenge() — stakes USDC + pays creation fee
 *   2. Opponent calls acceptChallenge() — stakes opposite side
 *   3. Market goes ACTIVE — anyone can buyShares / sellShares
 *   4. After deadline, resolution begins (proposeOutcome → jury → AI appeal)
 *   5. Winners call claimWinnings()
 */
contract ChallengeMarket is ReentrancyGuard {
    // ══════════════════════════════════════════
    //  ENUMS & STRUCTS
    // ══════════════════════════════════════════

    enum Status {
        OPEN,       // waiting for opponent
        ACTIVE,     // both sides filled, trading live
        RESOLVING,  // deadline passed, resolution in progress
        RESOLVED,   // outcome determined
        VOIDED      // unresolvable, refunds issued
    }

    enum ResolutionLayer {
        NONE,
        AUTO,       // data-feed auto-resolution
        JURY,       // community jury vote
        AI          // AI tribunal (appeal)
    }

    // ══════════════════════════════════════════
    //  STATE
    // ══════════════════════════════════════════

    IERC20 public immutable usdc;
    address public immutable factory;

    // Challenge info
    string public question;
    string public category;
    string public resolutionCriteria;
    uint256 public immutable deadline;
    address public immutable creator;
    address public opponent;
    bool public immutable creatorSide; // true = creator bet YES

    // Economics
    uint256 public immutable creationFee;       // $1 USDC (1e6)
    uint256 public immutable tradingFeeBps;     // 150 = 1.5%
    uint256 public immutable creatorFeeBps;     // 4000 = 40% of trading fee
    uint256 public immutable platformFeeBps;    // 5000 = 50% of trading fee
    uint256 public immutable resolutionFeeBps;  // 1000 = 10% of trading fee

    // Balances
    uint256 public totalYesShares;
    uint256 public totalNoShares;
    uint256 public totalCollateral;
    uint256 public totalVolume;
    uint256 public accumulatedCreatorFees;
    uint256 public accumulatedPlatformFees;
    uint256 public accumulatedResolutionFees;

    // Price (1e6 scale, same as existing PulsoMarket)
    uint256 public yesPrice; // 0 to 1e6
    uint256 public noPrice;

    // Positions
    mapping(address => uint256) public yesShares;
    mapping(address => uint256) public noShares;

    // Status & Resolution
    Status public status;
    bool public outcome; // true = YES won
    ResolutionLayer public resolvedBy;

    // Resolution state
    address public outcomeProposer;
    bool public proposedOutcome;
    uint256 public proposalTime;
    uint256 public proposalStake; // $5 USDC
    uint256 public constant EVIDENCE_PERIOD = 24 hours;
    uint256 public constant JURY_PERIOD = 48 hours;
    uint256 public constant VOID_TIMEOUT = 48 hours;

    // Referral tracking
    mapping(address => address) public referrer; // trader => who referred them

    // Claimed tracking
    mapping(address => bool) public hasClaimed;

    // ══════════════════════════════════════════
    //  EVENTS
    // ══════════════════════════════════════════

    event ChallengeCreated(address indexed creator, string question, bool creatorSide, uint256 stake);
    event ChallengeAccepted(address indexed opponent, uint256 stake);
    event SharesPurchased(address indexed buyer, bool isYes, uint256 usdcAmount, uint256 sharesReceived, uint256 newYesPrice, uint256 newNoPrice);
    event SharesSold(address indexed seller, bool isYes, uint256 sharesAmount, uint256 usdcReceived, uint256 newYesPrice, uint256 newNoPrice);
    event OutcomeProposed(address indexed proposer, bool outcome, uint256 stake);
    event ChallengeResolved(bool outcome, ResolutionLayer resolvedBy);
    event ChallengeVoided();
    event WinningsClaimed(address indexed user, uint256 amount);
    event CreatorFeesWithdrawn(address indexed creator, uint256 amount);
    event ReferralRecorded(address indexed trader, address indexed referrer);

    // ══════════════════════════════════════════
    //  MODIFIERS
    // ══════════════════════════════════════════

    modifier onlyFactory() {
        require(msg.sender == factory, "Only factory");
        _;
    }

    modifier onlyStatus(Status _status) {
        require(status == _status, "Wrong status");
        _;
    }

    // ══════════════════════════════════════════
    //  CONSTRUCTOR
    // ══════════════════════════════════════════

    constructor(
        address _usdc,
        address _factory,
        string memory _question,
        string memory _category,
        string memory _resolutionCriteria,
        uint256 _deadline,
        address _creator,
        bool _creatorSide,
        uint256 _creatorStake,
        uint256 _creationFee
    ) {
        usdc = IERC20(_usdc);
        factory = _factory;
        question = _question;
        category = _category;
        resolutionCriteria = _resolutionCriteria;
        deadline = _deadline;
        creator = _creator;
        creatorSide = _creatorSide;
        creationFee = _creationFee;

        // Fee split: 1.5% trading fee
        tradingFeeBps = 150;
        creatorFeeBps = 4000;   // 40% of fee → creator
        platformFeeBps = 5000;  // 50% of fee → platform
        resolutionFeeBps = 1000; // 10% of fee → resolution fund

        // Initial price: 50/50
        yesPrice = 500000; // 0.50
        noPrice = 500000;  // 0.50

        // Record creator's position
        uint256 shares = _creatorStake * 1e6 / 500000; // shares at 50¢
        if (_creatorSide) {
            yesShares[_creator] = shares;
            totalYesShares = shares;
        } else {
            noShares[_creator] = shares;
            totalNoShares = shares;
        }
        totalCollateral = _creatorStake;

        status = Status.OPEN;

        emit ChallengeCreated(_creator, _question, _creatorSide, _creatorStake);
    }

    // ══════════════════════════════════════════
    //  ACCEPT CHALLENGE
    // ══════════════════════════════════════════

    /**
     * @notice Opponent accepts the challenge by staking the opposite side
     */
    function acceptChallenge(uint256 _stake) external nonReentrant onlyStatus(Status.OPEN) {
        require(msg.sender != creator, "Cannot challenge yourself");
        require(_stake >= 1e6, "Min stake $1"); // minimum $1

        opponent = msg.sender;

        // Record opponent's position (opposite side of creator)
        uint256 shares = _stake * 1e6 / 500000;
        if (creatorSide) {
            // Creator is YES, opponent is NO
            noShares[msg.sender] = shares;
            totalNoShares += shares;
        } else {
            // Creator is NO, opponent is YES
            yesShares[msg.sender] = shares;
            totalYesShares += shares;
        }
        totalCollateral += _stake;

        // Recalculate prices based on total shares
        _updatePrices();

        status = Status.ACTIVE;

        // CEI: external call after all state changes
        require(usdc.transferFrom(msg.sender, address(this), _stake), "Transfer failed");

        emit ChallengeAccepted(msg.sender, _stake);
    }

    // ══════════════════════════════════════════
    //  TRADING (same AMM as PulsoMarket)
    // ══════════════════════════════════════════

    function buyShares(bool isYes, uint256 usdcAmount, uint256 minShares) 
        external nonReentrant onlyStatus(Status.ACTIVE) returns (uint256) 
    {
        require(block.timestamp < deadline, "Market expired");
        require(usdcAmount >= 100000, "Min $0.10"); // 0.1 USDC

        // Transfer USDC
        require(usdc.transferFrom(msg.sender, address(this), usdcAmount), "Transfer failed");

        // Calculate fee
        uint256 fee = Math.mulDiv(usdcAmount, tradingFeeBps, 10000);
        uint256 amountAfterFee = usdcAmount - fee;

        // Split fee
        uint256 creatorCut = Math.mulDiv(fee, creatorFeeBps, 10000);
        uint256 platformCut = Math.mulDiv(fee, platformFeeBps, 10000);
        uint256 resolutionCut = fee - creatorCut - platformCut;

        accumulatedCreatorFees += creatorCut;
        accumulatedPlatformFees += platformCut;
        accumulatedResolutionFees += resolutionCut;

        // Calculate shares (price-based minting, same as PulsoMarket)
        uint256 currentPrice = isYes ? yesPrice : noPrice;
        require(currentPrice > 0, "Price is zero");
        uint256 sharesToMint = Math.mulDiv(amountAfterFee, 1e6, currentPrice);
        require(sharesToMint >= minShares, "Slippage");

        // Record position
        if (isYes) {
            yesShares[msg.sender] += sharesToMint;
            totalYesShares += sharesToMint;
        } else {
            noShares[msg.sender] += sharesToMint;
            totalNoShares += sharesToMint;
        }

        totalCollateral += amountAfterFee;
        totalVolume += usdcAmount;

        _updatePrices();

        emit SharesPurchased(msg.sender, isYes, usdcAmount, sharesToMint, yesPrice, noPrice);
        return sharesToMint;
    }

    function sellShares(bool isYes, uint256 sharesAmount, uint256 minUsdc)
        external nonReentrant onlyStatus(Status.ACTIVE) returns (uint256)
    {
        require(block.timestamp < deadline, "Market expired");

        if (isYes) {
            require(yesShares[msg.sender] >= sharesAmount, "Not enough YES");
            yesShares[msg.sender] -= sharesAmount;
            totalYesShares -= sharesAmount;
        } else {
            require(noShares[msg.sender] >= sharesAmount, "Not enough NO");
            noShares[msg.sender] -= sharesAmount;
            totalNoShares -= sharesAmount;
        }

        uint256 currentPrice = isYes ? yesPrice : noPrice;
        uint256 usdcOut = Math.mulDiv(sharesAmount, currentPrice, 1e6);

        uint256 fee = Math.mulDiv(usdcOut, tradingFeeBps, 10000);
        uint256 payout = usdcOut - fee;

        // Split fee same as buy
        uint256 creatorCut = Math.mulDiv(fee, creatorFeeBps, 10000);
        uint256 platformCut = Math.mulDiv(fee, platformFeeBps, 10000);
        uint256 resolutionCut = fee - creatorCut - platformCut;

        accumulatedCreatorFees += creatorCut;
        accumulatedPlatformFees += platformCut;
        accumulatedResolutionFees += resolutionCut;

        require(payout <= totalCollateral, "Insufficient collateral");
        totalCollateral -= payout;
        totalVolume += usdcOut;

        require(payout >= minUsdc, "Slippage");

        _updatePrices();

        // CEI: external call after all state changes
        require(usdc.transfer(msg.sender, payout), "Transfer failed");

        emit SharesSold(msg.sender, isYes, sharesAmount, payout, yesPrice, noPrice);
        return payout;
    }

    // ══════════════════════════════════════════
    //  RESOLUTION
    // ══════════════════════════════════════════

    /**
     * @notice Propose an outcome (costs $5 stake)
     */
    function proposeOutcome(bool _outcome) external nonReentrant {
        require(status == Status.ACTIVE || status == Status.RESOLVING, "Not resolvable");
        require(block.timestamp >= deadline, "Not yet expired");
        require(outcomeProposer == address(0), "Already proposed");

        proposalStake = 5 * 1e6; // $5 USDC
        outcomeProposer = msg.sender;
        proposedOutcome = _outcome;
        proposalTime = block.timestamp;
        status = Status.RESOLVING;

        // CEI: external call after all state changes
        require(usdc.transferFrom(msg.sender, address(this), proposalStake), "Stake transfer failed");

        emit OutcomeProposed(msg.sender, _outcome, proposalStake);
    }

    /**
     * @notice Factory/oracle resolves the market (after jury vote or AI tribunal)
     */
    function resolve(bool _outcome, ResolutionLayer _layer) external onlyFactory {
        require(status == Status.RESOLVING || status == Status.ACTIVE, "Not resolvable");

        outcome = _outcome;
        resolvedBy = _layer;
        status = Status.RESOLVED;

        emit ChallengeResolved(_outcome, _layer);
    }

    /**
     * @notice Void the market — everyone gets refunds
     */
    function voidMarket() external onlyFactory {
        require(status != Status.RESOLVED, "Already resolved");
        status = Status.VOIDED;
        emit ChallengeVoided();
    }

    /**
     * @notice Mutual agreement resolution — both creator and opponent agree
     */
    function mutualResolve(bool _outcome) external nonReentrant {
        require(status == Status.ACTIVE || status == Status.RESOLVING, "Not resolvable");
        require(block.timestamp >= deadline, "Not yet expired");
        require(msg.sender == creator || msg.sender == opponent, "Not a party");

        // Simple: if both call with same outcome, it resolves
        // First call stores, second call finalizes if matching
        if (outcomeProposer == address(0)) {
            outcomeProposer = msg.sender;
            proposedOutcome = _outcome;
            proposalTime = block.timestamp;
        } else {
            require(msg.sender != outcomeProposer, "Already proposed");
            if (proposedOutcome == _outcome) {
                // Both agree — resolve
                outcome = _outcome;
                resolvedBy = ResolutionLayer.NONE;
                status = Status.RESOLVED;
                emit ChallengeResolved(_outcome, ResolutionLayer.NONE);
            } else {
                // Disagreement — escalate to jury (factory handles off-chain)
                status = Status.RESOLVING;
            }
        }
    }

    // ══════════════════════════════════════════
    //  CLAIMS & WITHDRAWALS
    // ══════════════════════════════════════════

    function claimWinnings() external nonReentrant {
        require(status == Status.RESOLVED || status == Status.VOIDED, "Not finalized");
        require(!hasClaimed[msg.sender], "Already claimed");

        hasClaimed[msg.sender] = true;
        uint256 payout;

        if (status == Status.VOIDED) {
            // Refund proportional to shares held
            uint256 totalShares = totalYesShares + totalNoShares;
            if (totalShares == 0) return;
            uint256 userShares = yesShares[msg.sender] + noShares[msg.sender];
            payout = totalCollateral * userShares / totalShares;
        } else {
            // Pay winners
            uint256 winningShares = outcome ? yesShares[msg.sender] : noShares[msg.sender];
            uint256 totalWinning = outcome ? totalYesShares : totalNoShares;
            if (totalWinning == 0 || winningShares == 0) return;
            payout = totalCollateral * winningShares / totalWinning;
        }

        require(payout > 0, "Nothing to claim");
        require(usdc.transfer(msg.sender, payout), "Transfer failed");

        emit WinningsClaimed(msg.sender, payout);
    }

    /**
     * @notice Creator withdraws accumulated trading fees (anytime)
     */
    function withdrawCreatorFees() external nonReentrant {
        require(msg.sender == creator, "Not creator");
        uint256 amount = accumulatedCreatorFees;
        require(amount > 0, "No fees");
        accumulatedCreatorFees = 0;
        require(usdc.transfer(creator, amount), "Transfer failed");
        emit CreatorFeesWithdrawn(creator, amount);
    }

    /**
     * @notice Factory withdraws platform + resolution fees
     */
    function withdrawPlatformFees() external onlyFactory {
        uint256 amount = accumulatedPlatformFees + accumulatedResolutionFees;
        require(amount > 0, "No fees");
        accumulatedPlatformFees = 0;
        accumulatedResolutionFees = 0;
        require(usdc.transfer(factory, amount), "Transfer failed");
    }

    // ══════════════════════════════════════════
    //  REFERRALS
    // ══════════════════════════════════════════

    function setReferrer(address _trader, address _referrer) external onlyFactory {
        if (referrer[_trader] == address(0) && _referrer != address(0) && _referrer != _trader) {
            referrer[_trader] = _referrer;
            emit ReferralRecorded(_trader, _referrer);
        }
    }

    // ══════════════════════════════════════════
    //  VIEW FUNCTIONS
    // ══════════════════════════════════════════

    function getPosition(address user) external view returns (uint256 yes, uint256 no) {
        return (yesShares[user], noShares[user]);
    }

    function getChallengeInfo() external view returns (
        string memory _question,
        string memory _category,
        string memory _resolutionCriteria,
        uint256 _deadline,
        address _creator,
        address _opponent,
        bool _creatorSide,
        uint256 _yesPrice,
        uint256 _noPrice,
        uint256 _totalVolume,
        uint256 _totalCollateral,
        uint8 _status,
        bool _outcome
    ) {
        return (
            question, category, resolutionCriteria, deadline,
            creator, opponent, creatorSide,
            yesPrice, noPrice, totalVolume, totalCollateral,
            uint8(status), outcome
        );
    }

    function getCreatorEarnings() external view returns (
        uint256 pending,
        uint256 totalVol,
        uint256 feeRate
    ) {
        return (accumulatedCreatorFees, totalVolume, creatorFeeBps);
    }

    function estimateBuy(bool isYes, uint256 usdcAmount) external view returns (uint256) {
        uint256 fee = Math.mulDiv(usdcAmount, tradingFeeBps, 10000);
        uint256 afterFee = usdcAmount - fee;
        uint256 price = isYes ? yesPrice : noPrice;
        if (price == 0) return 0;
        return Math.mulDiv(afterFee, 1e6, price);
    }

    function estimateSell(bool isYes, uint256 sharesAmount) external view returns (uint256) {
        uint256 price = isYes ? yesPrice : noPrice;
        uint256 gross = Math.mulDiv(sharesAmount, price, 1e6);
        uint256 fee = Math.mulDiv(gross, tradingFeeBps, 10000);
        return gross - fee;
    }

    // ══════════════════════════════════════════
    //  INTERNAL
    // ══════════════════════════════════════════

    function _updatePrices() internal {
        uint256 total = totalYesShares + totalNoShares;
        if (total == 0) {
            yesPrice = 500000;
            noPrice = 500000;
        } else {
            yesPrice = totalYesShares * 1e6 / total;
            noPrice = totalNoShares * 1e6 / total;
            // Ensure prices stay in bounds
            if (yesPrice < 10000) yesPrice = 10000;  // min 1%
            if (noPrice < 10000) noPrice = 10000;
            if (yesPrice > 990000) yesPrice = 990000; // max 99%
            if (noPrice > 990000) noPrice = 990000;
        }
    }
}
