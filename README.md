# PULSO Market — Smart Contracts

Solidity smart contracts for a **price-based prediction market AMM** with pool-distributed payouts. Designed for binary outcome markets and 1v1 social challenges, with a focus on capital efficiency and a clean, auditable accounting model.

![Tests](https://img.shields.io/badge/tests-48%2F48%20passing-brightgreen)
![Slither](https://img.shields.io/badge/slither-0%20findings-brightgreen)
![Solidity](https://img.shields.io/badge/solidity-0.8.20-blue)
![License](https://img.shields.io/badge/license-MIT-blue)

---

## Overview

Two contract systems live in this repo:

**Prediction Markets** (`PulsoMarket` + `PulsoFactory` + `PulsoOracle`) — a binary YES/NO outcome market backed by USDC. Unlike Polymarket's $1-per-share Conditional Token Framework, this contract uses a **price-based AMM** where shares are minted at the current AMM price and winners receive a **pro-rata share of the resolution pool** rather than a fixed $1 redemption. This trades fixed redemption value for capital efficiency: no need to fully collateralize every share-pair at $1.

**Challenges / Disputes** (`DisputeMarket` + `DisputeFactory`) — a 1v1 challenge format where two parties stake USDC on opposing sides of a question, with third-party traders speculating on the outcome. Resolution is via an AI tribunal.

Both systems share the same accounting discipline and were built with audit readiness as a first-class concern.

---

## Case Study: How Fuzz Testing Caught a $72K Solvency Bug

This is the most important section of this README. It demonstrates the engineering process behind the contracts, not just the result.

### The invariant

The core solvency invariant for `PulsoMarket` is:

```
contractBalance >= totalUsdcPool + accumulatedFees + seedReserve
```

In English: the actual USDC the contract holds must always be at least equal to the sum of (a) the trading pool, (b) fees owed to the platform, and (c) the seed liquidity reserve. If this ever drifts, the contract is either overcommitted (insolvent) or holding orphaned funds (silent loss).

### The discovery

I wrote a Hardhat invariant test suite (`test/SolvencyInvariant.test.js`) that asserts this invariant after every state-changing operation, with fuzz testing across 256+ runs covering buys, sells, claims, fee collection, and edge cases (1 wei trades, max-uint trades, dust amounts that round to zero).

The suite immediately surfaced a discrepancy: book value was drifting **above** actual contract balance after sell operations. On a market simulating $60M in cumulative trading volume, the drift compounded to **~$72,000 of phantom USDC** that the contract thought it owed but didn't actually hold.

### The root cause

In `sellShares()`:

```solidity
// BEFORE (bug):
uint256 fee = (gross * FEE_BPS) / BPS;
uint256 usdcOut = gross - fee;

totalUsdcPool -= usdcOut;       // <-- only subtracted NET
accumulatedFees += fee;          // <-- but ALSO credited fee separately
usdc.transfer(msg.sender, usdcOut);
```

The pool was decremented by `usdcOut` (the net amount sent to the user), but the fee was *also* credited to `accumulatedFees`. This double-counted the fee: it stayed implicitly inside `totalUsdcPool` AND was added to `accumulatedFees`. The invariant's left side stayed correct (real balance dropped by `usdcOut`); the right side gained `fee` worth of phantom liability.

At 1.5% trading fee on $60M volume = $900K in fees → mismatch grew linearly until something downstream (a winner claim, a fee collection) would silently underpay or revert.

### The fix

```solidity
// AFTER:
uint256 fee = Math.mulDiv(gross, FEE_BPS, BPS);
uint256 usdcOut = gross - fee;

totalUsdcPool -= gross;          // <-- subtract GROSS
accumulatedFees += fee;          // <-- fee correctly accounted in its own bucket
usdc.transfer(msg.sender, usdcOut);
```

The full `gross` amount conceptually leaves the pool. Of it, `usdcOut` physically leaves the contract (to the user) and `fee` stays in the contract under the `accumulatedFees` ledger. Now both sides of the invariant move in lockstep.

### The verification

A passing fuzz test isn't sufficient verification when you change accounting code — you can swap one bug for another that the fuzzer doesn't reach. So I did a manual line-by-line walkthrough of two complete lifecycles:

- **Scenario A:** Single $1,000 buy → sell → fee collection. Verified `pool + fees + seed == contractBalance` at every step, exact to the wei.
- **Scenario B:** Two-sided market ($500 YES + $500 NO) → resolution → winner claim → fee collection → seed reclaim. Verified the contract drains to exactly $0 with all flows reconciled (zero-sum after fees).

Both scenarios reconciled. The invariant suite then ran clean across all 27 fuzz tests post-fix.

### What I learned

Three things this bug reinforced:

1. **Invariants beat spot tests.** Unit tests check that "buy 100 shares returns 100 shares." Invariants check that *no sequence of operations* can break the system's solvency contract. The bug was in code that "worked" — every individual function returned the right value to the caller. Only the cross-function global state was wrong.
2. **Fix verification ≠ test passing.** When you change accounting, prove the new behavior matches the new invariant by hand. Tests can give false confidence if they were written to match the buggy behavior.
3. **Pre-mainnet is the only acceptable place to find this.** A $72K silent drift on a deployed contract is a cap-table-altering event for a startup. The cost of writing the invariant suite was a few hours. The cost of catching this in production would have been the company.

---

## Architecture

### Prediction market contracts

```
PulsoFactory ──creates──> PulsoMarket (per question)
                               │
                               └──reads from──> PulsoOracle
```

- **`PulsoFactory`** — deploys new markets, tracks all created markets, owner-only resolution authority.
- **`PulsoMarket`** — individual prediction market. Holds USDC collateral, manages YES/NO share balances, computes prices via a constant-product-style formula with seeded liquidity, distributes winnings pro-rata at resolution.
- **`PulsoOracle`** — resolution authority that the factory calls into; designed to be replaceable with a decentralized oracle (UMA / Chainlink) without changing market contracts.

### Challenge contracts

```
DisputeFactory ──creates──> DisputeMarket (per challenge)
```

- **`DisputeFactory`** — deploys new 1v1 challenges, holds creator stats, sets fee policy.
- **`DisputeMarket`** — individual challenge. Creator stakes on one side; an opponent accepts the opposing side; both stakes lock until resolution. Third-party traders can speculate on the outcome via the same AMM mechanics. Resolution is via an external tribunal call.

### The pool-payout model

Most prediction market contracts (Polymarket, Gnosis CTF) use a **$1-per-share** model: every YES + NO pair is fully collateralized at $1, and winners redeem at exactly $1 per share. This is simple but capital-inefficient.

PulsoMarket uses a **pool-payout model**:

- Shares are minted at the current AMM price (e.g., 30¢, 70¢)
- USDC paid in is added to the pool, minus fees
- At resolution, winners split the **entire pool** proportionally: `payout = (userShares * totalUsdcPool) / totalWinningShares`
- The `seedReserve` (initial liquidity) is **carved out** of the payout calculation — it absorbs early-market trading slippage but is never paid as winnings

The trade-off: shares don't have a fixed redemption value. A winner's payout depends on the pool composition at resolution time. In exchange, the contract doesn't need to lock $1 for every share-pair, freeing up capital for actual market depth.

---

## Security

### Static analysis

Slither runs clean on all production contracts:

```
$ slither . --exclude-informational --exclude-low

Result: 0 High, 0 Medium findings
```

The initial run surfaced 12 Medium findings (3 CEI-pattern reentrancy violations, 9 divide-before-multiply precision issues). All resolved:
- Reentrancy findings fixed by reordering state updates before external calls (CEI compliance) while keeping `nonReentrant` modifiers in place as defense in depth.
- Precision findings fixed using OpenZeppelin's `Math.mulDiv` for full 512-bit intermediate precision.

### Audit checklist

Manual audit pass against the following criteria, per user-facing function:

- [x] Access control on owner/admin functions
- [x] `ReentrancyGuard` on all functions that call external contracts after state changes
- [x] No trading allowed when `state != ACTIVE`
- [x] Resolution callable exactly once via cached `outcome` variable
- [x] No double fee deduction across buy → sell → claim path
- [x] Win-side balance correctly zeroed after claim (no double-claim)
- [x] Events emitted for every state change
- [x] `SafeERC20` patterns for USDC transfers
- [x] No unbounded loops over user-controlled arrays
- [x] Solvency invariant `balance >= pool + fees + seed` holds across all operations

### Trust assumptions

- The factory `owner` is a trusted multisig with authority to resolve markets via the oracle.
- USDC is assumed to be the canonical Circle USDC on Polygon — a standard ERC-20 with no transfer hooks.
- The seed reserve is provided at market creation and is reclaimable only by the factory owner post-resolution.

### External audit

Planned third-party audit by Hacken.io prior to mainnet deployment. This repo is the audit-ready snapshot.

---

## Testing

### Run the full suite

```bash
npm install
npx hardhat compile
npx hardhat test
```

Expected output: **48/48 tests passing**

```
PulsoMarket.test.js       21 tests   ✓
SolvencyInvariant.test.js 27 tests   ✓
```

### What's covered

- **Unit tests** (`PulsoMarket.test.js`) — function-level behavior: market creation, buy/sell mechanics, price calculations, resolution, winner claims, fee collection, access control, edge cases.
- **Invariant tests** (`SolvencyInvariant.test.js`) — global state assertions across fuzzed sequences of operations. The solvency invariant is asserted after every state-changing call.

### Static analysis

```bash
pip install slither-analyzer
slither . --exclude-informational --exclude-low
```

### Gas reporting

```bash
REPORT_GAS=true npx hardhat test
```

---

## Project structure

```
pulso-market/
├── contracts/
│   ├── PulsoMarket.sol         # Individual prediction market
│   ├── PulsoFactory.sol        # Market deployment + registry
│   ├── PulsoOracle.sol         # Resolution authority
│   ├── DisputeMarket.sol       # Individual 1v1 challenge
│   ├── DisputeFactory.sol      # Challenge deployment + registry
│   └── MockUSDC.sol            # Test-only USDC (not deployed to mainnet)
├── test/
│   ├── PulsoMarket.test.js     # Unit tests
│   └── SolvencyInvariant.test.js  # Invariant + fuzz tests
├── scripts/
│   ├── deploy.js               # Deploy core market system
│   └── deploy-disputes.js      # Deploy challenge system
├── hardhat.config.js
├── package.json
├── .env.example
└── README.md
```

---

## Local development

### Prerequisites

- Node.js 18+
- npm or yarn

### Setup

```bash
git clone https://github.com/Littania/pulso-market.git
cd pulso-market
npm install
cp .env.example .env
# Edit .env with your RPC URLs and deployer private key
```

### Compile

```bash
npx hardhat compile
```

### Test

```bash
npx hardhat test
```

### Deploy to Polygon Amoy testnet

```bash
npx hardhat run scripts/deploy.js --network amoy
```

### Verify on Polygonscan

```bash
npx hardhat verify --network amoy <CONTRACT_ADDRESS> <CONSTRUCTOR_ARGS>
```

---

## Deployed addresses (Polygon Amoy testnet)

| Contract | Address |
|----------|---------|
| `PulsoFactory` | `0x047327Ea642735343B0869176EB868E7c294715b` |
| `ChallengeFactory` | `0x6298B0223C478Bde33317bD9C12355eB8170EbDF` |
| `MockUSDC` | `0xACc348EE35c398f0A745488901f7D9C8226e170E` |

Mainnet addresses will be published post-audit.

---

## About

Built by **Dmitriy Chubykin** as the smart contract layer for a prediction market platform targeting Russian-speaking markets. The contracts are part of a larger project that includes a Next.js frontend, Privy authentication, and Supabase indexing — all of which are maintained in separate repositories.

Background: solo founder, learning Solidity in 2026 to ship audit-ready production contracts. The bug case study above is a real one from this codebase, caught pre-mainnet by the test suite documented here.

**Contact:** veriza51@gmail.com
**GitHub:** [@Littania](https://github.com/Littania)

---

## License

MIT — see [LICENSE](./LICENSE).
