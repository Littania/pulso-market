// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "./DisputeMarket.sol";

/**
 * @title ChallengeFactory
 * @notice Deploys ChallengeMarket instances, manages resolution, collects fees.
 *         Separate from MarketFactory — challenges have different economics.
 */
contract ChallengeFactory is Ownable {
    IERC20 public immutable usdc;

    // All deployed challenges
    address[] public challenges;
    mapping(address => bool) public isChallenge;

    // Config
    uint256 public creationFee = 1e6; // $1 USDC
    uint256 public constant minStake = 1e6;    // $1 USDC minimum
    uint256 public constant maxStake = 10000 * 1e6; // $10,000 USDC maximum

    // Resolution
    mapping(address => address) public resolvers; // challenge => authorized resolver

    // Creator stats (for leaderboard/tiers)
    mapping(address => uint256) public creatorMarketCount;
    mapping(address => uint256) public creatorTotalVolume;

    // Referral fee (from platform's share, not additional)
    uint256 public constant referralFeeBps = 1000; // 10% of platform fee to referrer

    // ══════════════════════════════════════════
    //  EVENTS
    // ══════════════════════════════════════════

    event ChallengeDeployed(
        address indexed challenge,
        address indexed creator,
        string question,
        string category,
        uint256 deadline,
        uint256 stake
    );
    event ChallengeResolvedByFactory(address indexed challenge, bool outcome, uint8 layer);
    event ChallengeVoidedByFactory(address indexed challenge);
    event CreationFeeUpdated(uint256 newFee);
    event ResolverSet(address indexed challenge, address indexed resolver);

    // ══════════════════════════════════════════
    //  CONSTRUCTOR
    // ══════════════════════════════════════════

    constructor(address _usdc) Ownable(msg.sender) {
        usdc = IERC20(_usdc);
    }

    // ══════════════════════════════════════════
    //  CREATE CHALLENGE
    // ══════════════════════════════════════════

    /**
     * @notice Create a new challenge market
     * @param _question The dispute question
     * @param _category Category tag (from categories.js)
     * @param _resolutionCriteria How this challenge should be resolved
     * @param _deadline Unix timestamp when market expires
     * @param _creatorSide true = creator bets YES, false = NO
     * @param _stake Creator's initial stake in USDC (6 decimals)
     */
    function createChallenge(
        string calldata _question,
        string calldata _category,
        string calldata _resolutionCriteria,
        uint256 _deadline,
        bool _creatorSide,
        uint256 _stake
    ) external returns (address) {
        require(bytes(_question).length > 0, "Empty question");
        require(bytes(_resolutionCriteria).length > 0, "Need resolution criteria");
        require(_deadline > block.timestamp + 1 hours, "Deadline too soon");
        require(_deadline < block.timestamp + 365 days, "Deadline too far");
        require(_stake >= minStake, "Below min stake");
        require(_stake <= maxStake, "Above max stake");

        // Collect creation fee + stake
        uint256 totalTransfer = creationFee + _stake;
        require(usdc.transferFrom(msg.sender, address(this), totalTransfer), "Transfer failed");

        // Deploy challenge contract
        ChallengeMarket challenge = new ChallengeMarket(
            address(usdc),
            address(this),
            _question,
            _category,
            _resolutionCriteria,
            _deadline,
            msg.sender,
            _creatorSide,
            _stake,
            creationFee
        );

        // Send stake to challenge contract
        require(usdc.transfer(address(challenge), _stake), "Stake transfer failed");

        // Track
        address addr = address(challenge);
        challenges.push(addr);
        isChallenge[addr] = true;
        creatorMarketCount[msg.sender]++;

        emit ChallengeDeployed(addr, msg.sender, _question, _category, _deadline, _stake);
        return addr;
    }

    // ══════════════════════════════════════════
    //  RESOLUTION (called by backend after jury/AI)
    // ══════════════════════════════════════════

    /**
     * @notice Resolve a challenge (owner or authorized resolver)
     */
    function resolveChallenge(
        address _challenge,
        bool _outcome,
        ChallengeMarket.ResolutionLayer _layer
    ) external {
        require(isChallenge[_challenge], "Not a challenge");
        require(
            msg.sender == owner() || msg.sender == resolvers[_challenge],
            "Not authorized"
        );

        ChallengeMarket(_challenge).resolve(_outcome, _layer);

        // Update creator volume stats
        address creator = ChallengeMarket(_challenge).creator();
        creatorTotalVolume[creator] += ChallengeMarket(_challenge).totalVolume();

        emit ChallengeResolvedByFactory(_challenge, _outcome, uint8(_layer));
    }

    /**
     * @notice Void a challenge (refund everyone)
     */
    function voidChallenge(address _challenge) external {
        require(isChallenge[_challenge], "Not a challenge");
        require(
            msg.sender == owner() || msg.sender == resolvers[_challenge],
            "Not authorized"
        );

        ChallengeMarket(_challenge).voidMarket();
        emit ChallengeVoidedByFactory(_challenge);
    }

    /**
     * @notice Set authorized resolver for a challenge (e.g., jury contract or backend)
     */
    function setResolver(address _challenge, address _resolver) external onlyOwner {
        require(isChallenge[_challenge], "Not a challenge");
        resolvers[_challenge] = _resolver;
        emit ResolverSet(_challenge, _resolver);
    }

    // ══════════════════════════════════════════
    //  FEES
    // ══════════════════════════════════════════

    /**
     * @notice Collect platform fees from a challenge
     */
    function collectFees(address _challenge) external onlyOwner {
        require(isChallenge[_challenge], "Not a challenge");
        ChallengeMarket(_challenge).withdrawPlatformFees();
    }

    /**
     * @notice Withdraw accumulated creation fees + platform fees
     */
    function withdrawFees() external onlyOwner {
        uint256 balance = usdc.balanceOf(address(this));
        require(balance > 0, "No fees");
        require(usdc.transfer(owner(), balance), "Transfer failed");
    }

    /**
     * @notice Update creation fee
     */
    function setCreationFee(uint256 _fee) external onlyOwner {
        require(_fee <= 100 * 1e6, "Fee too high"); // max $100
        creationFee = _fee;
        emit CreationFeeUpdated(_fee);
    }

    // ══════════════════════════════════════════
    //  VIEW
    // ══════════════════════════════════════════

    function getChallengeCount() external view returns (uint256) {
        return challenges.length;
    }

    function getAllChallenges() external view returns (address[] memory) {
        return challenges;
    }

    function getChallenges(uint256 offset, uint256 limit) external view returns (address[] memory) {
        uint256 len = challenges.length;
        if (offset >= len) return new address[](0);
        uint256 end = offset + limit;
        if (end > len) end = len;
        address[] memory result = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            result[i - offset] = challenges[i];
        }
        return result;
    }

    function getCreatorStats(address _creator) external view returns (
        uint256 marketsCreated,
        uint256 totalVol
    ) {
        return (creatorMarketCount[_creator], creatorTotalVolume[_creator]);
    }
}
