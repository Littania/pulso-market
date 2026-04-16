// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;
interface IPulsoFactory {
    function resolveMarket(address market, bool outcome) external;
}

/// @title PulsoOracle - Market resolution oracle
/// @notice Phase 1: Manual resolution by trusted operator
/// @notice Phase 2: UMA Optimistic Oracle integration (upgrade path)
/// @dev Simple oracle for MVP. Replace with UMA integration post-audit.
contract PulsoOracle {
    // ============ STATE ============

    address public owner;
    address public factory;

    // Authorized resolvers (can submit outcomes)
    mapping(address => bool) public isResolver;

    // Resolution requests
    struct ResolutionRequest {
        address market;
        bool proposed;       // Has outcome been proposed
        bool outcome;        // Proposed outcome
        uint256 proposedAt;  // When outcome was proposed
        bool finalized;      // Is outcome final
        address proposer;
    }

    mapping(address => ResolutionRequest) public requests;

    // Dispute window: 24 hours after proposal before finalization
    uint256 public constant DISPUTE_WINDOW = 24 hours;

    // ============ EVENTS ============

    event OutcomeProposed(address indexed market, bool outcome, address indexed proposer);
    event OutcomeFinalized(address indexed market, bool outcome);
    event OutcomeDisputed(address indexed market, address indexed disputer);
    event ResolverAdded(address indexed resolver);
    event ResolverRemoved(address indexed resolver);

    // ============ MODIFIERS ============

    modifier onlyOwner() {
        require(msg.sender == owner, "Only owner");
        _;
    }

    modifier onlyResolver() {
        require(isResolver[msg.sender] || msg.sender == owner, "Not resolver");
        _;
    }

    // ============ CONSTRUCTOR ============

    constructor() {
        owner = msg.sender;
        isResolver[msg.sender] = true;
    }

    // ============ RESOLUTION FLOW ============

    /// @notice Step 1: Propose an outcome for a market
    /// @param market Address of the PulsoMarket contract
    /// @param _outcome true = YES wins, false = NO wins
    function proposeOutcome(address market, bool _outcome) external onlyResolver {
        ResolutionRequest storage req = requests[market];
        require(!req.finalized, "Already finalized");

        req.market = market;
        req.proposed = true;
        req.outcome = _outcome;
        req.proposedAt = block.timestamp;
        req.proposer = msg.sender;

        emit OutcomeProposed(market, _outcome, msg.sender);
    }

    /// @notice Step 2: Finalize after dispute window passes
    /// @dev Anyone can call this after the dispute window
    function finalizeOutcome(address market) external {
        ResolutionRequest storage req = requests[market];
        require(req.proposed, "Not proposed");
        require(!req.finalized, "Already finalized");
        require(
            block.timestamp >= req.proposedAt + DISPUTE_WINDOW,
            "Dispute window active"
        );

        req.finalized = true;

        // Call the factory to resolve the market
        // The factory's resolveMarket function requires msg.sender == oracle
        // This contract IS the oracle
        IPulsoFactory(factory).resolveMarket(market, req.outcome);

        emit OutcomeFinalized(market, req.outcome);
    }

    /// @notice Owner can dispute and override a proposed outcome
    function disputeOutcome(address market, bool correctOutcome) external onlyOwner {
        ResolutionRequest storage req = requests[market];
        require(req.proposed, "Not proposed");
        require(!req.finalized, "Already finalized");

        // Override the outcome
        req.outcome = correctOutcome;
        req.proposedAt = block.timestamp; // Reset dispute window
        req.proposer = msg.sender;

        emit OutcomeDisputed(market, msg.sender);
        emit OutcomeProposed(market, correctOutcome, msg.sender);
    }

    /// @notice Emergency: Owner can immediately finalize (skip dispute window)
    function emergencyFinalize(address market, bool _outcome) external onlyOwner {
        ResolutionRequest storage req = requests[market];
        require(!req.finalized, "Already finalized");

        req.proposed = true;
        req.outcome = _outcome;
        req.finalized = true;
        req.proposer = msg.sender;

        IPulsoFactory(factory).resolveMarket(market, _outcome);
        emit OutcomeFinalized(market, _outcome);
    }

    // ============ ADMIN ============

    function setFactory(address _factory) external onlyOwner {
        require(_factory != address(0), "Invalid factory");
        factory = _factory;
    }

    function addResolver(address resolver) external onlyOwner {
        isResolver[resolver] = true;
        emit ResolverAdded(resolver);
    }

    function removeResolver(address resolver) external onlyOwner {
        isResolver[resolver] = false;
        emit ResolverRemoved(resolver);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "Invalid");
        owner = newOwner;
    }

    // ============ VIEW ============

    function getRequest(address market)
        external
        view
        returns (
            bool proposed,
            bool _outcome,
            uint256 proposedAt,
            bool finalized,
            address proposer,
            bool canFinalize
        )
    {
        ResolutionRequest storage req = requests[market];
        return (
            req.proposed,
            req.outcome,
            req.proposedAt,
            req.finalized,
            req.proposer,
            req.proposed && !req.finalized && block.timestamp >= req.proposedAt + DISPUTE_WINDOW
        );
    }
}
