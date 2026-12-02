# Security review — LendingProtocol (branding TBD)

> **Scope:** `src/` (Comptroller, Market, JumpRateModel, SimplePriceOracle, WzkLTC,
> TestToken, interfaces) at the state deployed by `script/Deploy.s.sol`.
> **Method:** Slither 0.11.6 static analysis + manual review against classic lending
> bug classes + a 32-test Foundry suite (all passing), including a regression test for
> the first-depositor inflation attack.
> **Verdict for testnet:** suitable for LitVM testnet with valueless tokens.
> **Verdict for mainnet:** NOT suitable without a professional audit, a real oracle,
> and the hardening listed under "Mainnet blockers".

## Slither findings and dispositions

### High — 1 found, fixed

| Finding | Disposition |
|---|---|
| `reentrancy-balance` in `Market.redeemUnderlying` — payout was validated *after* the underlying transfer inside `_redeem` | **Fixed.** The post-transfer check was redundant (the share burn already rounds up, guaranteeing payout ≥ request by construction). Removed; `redeemUnderlying` now computes shares, then redeems with no balance-dependent logic after any external call. |

### Medium — 14 found: 1 fixed in code, 13 false positives (rationale below)

| Finding | Disposition |
|---|---|
| `unused-return` — `Comptroller.setCollateralFactor` ignored the oracle's return value | **Fixed.** The returned price is now bound and explicitly checked nonzero (defense in depth; the oracle also reverts on zero/stale). |
| `reentrancy-no-eth` ×3 — `Market.borrow`, `Market.liquidateBorrow`, `Comptroller.exitMarket` write state after external calls | **False positive under the protocol's guard model.** All three functions are `nonReentrant` (market-level for borrow/liquidate; Comptroller-level for exitMarket). External calls go only to protocol contracts (Comptroller hooks, market `accrueInterest`, rate-model views) and the admin-listed underlying ERC20. In `borrow`, the borrow snapshot and `totalBorrows` are written *before* the token transfer (CEI). In `liquidateBorrow`, the repay state write precedes `seize`. The detector does not credit cross-contract guards; Compound's hook architecture triggers the same class of finding. Residual assumption: underlyings must be hook-free ERC20s (see "Trust assumptions"). |
| `incorrect-equality` ×10 — strict equality in `mint`, `_redeem`, `_repayBorrow`, `liquidateBorrow`, `accrueInterest`, `borrowBalanceStored`, `SimplePriceOracle.getUnderlyingPrice` | **False positives.** Every flagged comparison is a zero check (`amount == 0`, `principal == 0`, `price == 0`) or the accrual idempotency check (`block.timestamp == accrualTimestamp`). None compares a manipulable balance or price for equality in a value-transfer decision. Zero checks are the correct guard in each case. |

### Low / Informational — accepted with rationale

| Finding | Rationale |
|---|---|
| `calls-loop` ×38 (Comptroller liquidity loops) | Loops iterate an account's *entered* markets, which are a subset of admin-listed markets (4 at launch). Membership can only be created for listed markets, so loop length is bounded by the admin-controlled market count. |
| `missing-zero-check` — `setPauseGuardian` | Intentional: setting the guardian to `address(0)` disables the guardian role. |
| `reentrancy-benign` ×5 | State writes after external calls inside `nonReentrant` functions where ordering is safe (e.g. events after transfers). No value can be extracted; guards block reentry. |
| `timestamp` ×7 | Interest accrual and oracle staleness inherently use `block.timestamp`. Validator drift is bounded to seconds; accrual periods and the 7-day staleness window make this immaterial. |
| `low-level-calls` — `WzkLTC.withdraw` | The native-asset send checks the return value and is `nonReentrant`; burn happens before the send (CEI). |
| `pragma` | Contracts declare `^0.8.26`; the compiler is pinned to 0.8.26 in `foundry.toml`. |

## Manual review — classic lending bug classes

### Exchange-rate manipulation / first-depositor inflation — mitigated
The exchange rate uses an ERC4626-style virtual offset (`VIRTUAL_ASSETS = 1`,
`VIRTUAL_SHARES = 1_000_000`): inflating the rate by donation requires donating
~10⁶× the victim's deposit to steal a meaningful amount, and the attacker cannot
recover the donation. Regression test `test_FirstDepositorInflationAttackFails`:
attacker deposits 1 tUSD, donates 100,000 tUSD, victim deposits 10,000 tUSD — victim
recovers ≥ 9,990 tUSD and the attacker recovers less than the 101,000 tUSD spent.
Direct donations otherwise accrue to all suppliers pro-rata (Compound semantics) and
cannot extract other users' principal.

### Oracle manipulation — testnet trust model, fail-closed guards
`SimplePriceOracle` prices are admin-set: the owner can move any price arbitrarily.
This is the single largest trust assumption and is acceptable **only** on testnet.
Guards that limit accident (not malice): zero prices revert at set and read time;
prices older than `maxStaleness` (7 days) revert on read; a sanity cap
(`MAX_PRICE = 1e27`) bounds fat-finger sets; setting a nonzero collateral factor
requires a live price. Reads fail closed: borrows and liquidations halt on stale
prices, while repays always work and debt-free accounts can always redeem/exit/
transfer (liveness path added during this review, covered by
`test_DebtFreeRedeemWorksWithStaleOracle`).

### Rounding — protocol-favored where it matters
Shares minted and assets redeemed round down; `redeemUnderlying` burns shares rounded
up (payout never below request); seize shares round down; liquidation repay is capped
by the close factor computed with floor. Borrow balances truncate (Compound-style):
an earlier revision rounded borrow balances *up*, which let an individual's balance
exceed `totalBorrows` by 1 wei and made full repays underflow — caught by
`test_InterestAccrual`, fixed by truncating (dust < 1 wei per account favors
borrowers, exactly as in Compound), plus a saturating subtraction on `totalBorrows`
so repays can never brick on dust.

### Liquidation math — verified
`seizeShares = repayAmount × priceBorrowed × incentive / (priceCollateral × exchangeRate)`,
each leg normalized by its underlying's decimals (tested across 6/8/18-decimal pairs).
Repay is capped at `closeFactor × borrowBalance` (50%); seize is capped at the
borrower's actual share balance so deep-underwater liquidations still execute instead
of reverting (`test_SeizeCappedAtCollateral`); a zero-seize liquidation reverts to
protect liquidators from pure-loss calls (bad-debt cleanup remains possible via
`repayBorrowBehalf`). Same-market liquidation (borrowed == collateral market) works:
the seize transfer bypasses the ordinary transfer-liquidity hook via an internal flag
while still passing `seizeAllowed`.

### Reentrancy — layered guards
Markets guard every state-changing external; the Comptroller guards its
state-changing hooks (`borrowAllowed`, `redeemAllowed`, `liquidateBorrowAllowed`,
`enterMarkets`, `exitMarket`), blocking cross-market reentry into liquidity-sensitive
operations during hook execution. Token movements use `SafeERC20` and measure actual
received amounts. Residual surface: a hook-bearing underlying (ERC777-style) could
reenter during a transfer window; mitigated by the listing policy — only hook-free
ERC20s (WzkLTC and the test tokens qualify). Listing any other token requires
re-audit.

### Interest accrual safety
Borrow rate is hard-capped at 1000% APR; accrual is idempotent within a timestamp and
monotonic. `totalReserves ≤ totalBorrows` holds by construction (reserves only grow
by the reserve-factor share of interest that also increases `totalBorrows`), so the
exchange-rate numerator cannot underflow. Rate-model parameters are immutable.

### Admin powers & pause design
Admin (Ownable2Step) controls: market listing, collateral factors (≤90%), borrow
caps, close factor (5–90%), liquidation incentive (1.0–1.5×), oracle selection and
prices, reserve withdrawal, market comptroller/rate-model/reserve-factor changes,
unpausing. Pause guardian can pause mint/borrow/transfer/seize but cannot unpause;
repays are unpausable. Lowering a collateral factor can instantly liquidate accounts —
an operational risk to announce in advance. If the admin key is lost while seize is
paused, liquidations stay paused (repays and debt-free exits still work).

## Trust assumptions (testnet)

1. Admin/oracle owner is honest and refreshes prices at least weekly.
2. Underlyings are the deployed WzkLTC and TestToken contracts (hook-free, non-rebasing).
3. LitVM testnet sequencer/validator set behaves (timestamp drift bounded).
4. Test tokens are valueless; no user should deposit real assets.

## Factory deploy path (added 2026-12-02)

`FactoryCore` + `FactoryMarkets` wrap deployment into 5 wallet signatures (see
DEPLOY.md). Slither 0.11.6 over the full project initially flagged 4 High
(unchecked share transfers) and 8 Medium (unused mint/approve returns) in
`FactoryMarkets`; all were fixed by checking every return value
(`ApproveFailed` / `SeedMintFailed` / `SeedTransferFailed` reverts), after which
the factories report **0 Slither findings**. Remaining project findings are in the
core contracts and dispositioned above (Compound-pattern callbacks into the
Comptroller, timestamp comparisons inherent to interest accrual, WzkLTC's
low-level ETH send). The phone flow is covered by `test/FactoryDeploy.t.sol`
(7 tests) and was simulated end-to-end against a local chain using the deploy
page's exact bytecode and ABIs. The factories are single-use by construction:
`configureAndSeed` and `seed` are deployer/core-only and once-only, and ownership
of every long-lived contract ends with the deployer — the factories hold no
privileges after seeding.

## Mainnet blockers (must all be resolved before any real-value deployment)

1. Professional third-party audit of the final code.
2. Replace `SimplePriceOracle` with a manipulation-resistant oracle (e.g. Chainlink
   feeds with deviation/heartbeat checks, or a TWAP design) — admin-set prices are
   disqualifying for mainnet.
3. Move admin to a multisig + timelock; separate oracle, guardian, and treasury roles.
4. Remove `TestToken` markets; list only reviewed production assets with per-asset
   risk analysis (liquidity, volatility, decimals, transfer behavior).
5. Revisit parameters with market data (collateral factors, caps, rate curves) and
   add supply caps / isolation mode consideration for long-tail collateral.
6. Invariant/fuzz campaign (stateful fuzzing of supply/borrow/liquidate sequences)
   and a bug bounty before launch.
