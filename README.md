# Leander — Compound-style lending for LitVM testnet (LiteForge)

> **Leander** — lending markets for zkLTC, tETH and tBTC against tUSD on LitVM LiteForge testnet.
> Contract and file naming is intentionally neutral.
>
> ⚠️ **TESTNET ONLY.** This code targets the LitVM testnet (LiteForge, chain ID 4441) with
> valueless test tokens and a manually-priced oracle. It has **not** had a professional
> audit and must not be deployed to mainnet or used with real value without one.

## Overview

A Compound v2-style lending protocol, modernized:

- **Suppliers** deposit an ERC20 underlying into a market and receive market shares
  (the market contract itself is the share ERC20). Shares appreciate against the
  underlying as borrowers pay interest.
- **Borrowers** enter markets to post supplied shares as collateral, then borrow
  underlying against them up to the market's collateral factor.
- **Liquidators** repay part of an undercollateralized borrower's debt and seize
  collateral shares at a bonus (liquidation incentive).
- The **Comptroller** (risk engine) lists markets, tracks collateral factors, borrow
  caps, account membership, and global liquidation parameters, and vets every
  state-changing market action through hooks.
- Interest accrues **per second** via a jump rate model (see below for why not per-block).

Chain: LitVM testnet (LiteForge), chain ID `4441`, RPC
`https://rpc.testnet.liteforge.zeeve.net/`, explorer
`https://explorer.testnet.liteforge.zeeve.net/`. Native gas asset: zkLTC.

## Contracts

| Contract | Role |
|---|---|
| `src/Comptroller.sol` | Risk engine: market listing, collateral factors, borrow caps, membership, liquidity/shortfall accounting, liquidation parameters, pause controls, action hooks |
| `src/Market.sol` | One lending market per underlying (cToken-style): supply/redeem, borrow/repay, liquidation/seize, per-second interest accrual, reserves |
| `src/JumpRateModel.sol` | Jump interest rate model (base + slope, jump slope above kink), quoted per second |
| `src/SimplePriceOracle.sol` | **Testnet-only** admin-settable price oracle with zero/staleness guards |
| `src/WzkLTC.sol` | 1:1 wrapper for native zkLTC (WETH9 pattern) |
| `src/TestToken.sol` | **Testnet-only** faucet ERC20s used as market underlyings (tUSD, tETH, tBTC) |
| `src/interfaces/` | `IComptroller`, `IMarket`, `IInterestRateModel`, `IPriceOracle` |

### Why WzkLTC instead of a native (cEther-style) market?

Native-asset markets duplicate the entire mint/borrow/repay/liquidate code path with
payable variants — a second implementation to audit and a classic source of
native-vs-ERC20 accounting bugs. Wrapping zkLTC 1:1 into an ERC20 lets the zkLTC market
run the **exact same audited code path** as every other market. The cost is one extra
wrap/unwrap step in the UI; the benefit is a single, uniform accounting implementation.
The wrapper itself is the canonical WETH9 pattern (deposit mints 1:1, withdraw burns
then sends, reentrancy-guarded).

### Why per-second interest instead of per-block?

LitVM is an Arbitrum Orbit L2: L2 block numbers advance far faster than Ethereum
mainnet blocks, so Compound's per-block rates with a fixed blocks-per-year constant
would misprice interest. Markets here accrue over elapsed wall-clock seconds and the
rate model quotes per-second rates.

## Parameters (testnet launch configuration)

| Parameter | Value |
|---|---|
| Collateral factor — zkLTC (WzkLTC) | 70% |
| Collateral factor — tUSD | 85% |
| Collateral factor — tETH | 75% |
| Collateral factor — tBTC | 75% |
| Close factor | 50% |
| Liquidation incentive | 8% (seize multiplier 1.08×) |
| Reserve factor (all markets) | 10% |
| Borrow cap — zkLTC market | 50,000 zkLTC |
| Borrow cap — tUSD market | 1,000,000 tUSD |
| Borrow cap — tETH market | 1,000 tETH |
| Borrow cap — tBTC market | 100 tBTC |
| Rate model base rate | 2% APR |
| Rate model multiplier | 18% APR per 100% utilization |
| Rate model jump multiplier | 400% APR per 100% excess utilization |
| Rate model kink | 80% utilization (borrow APR at kink: 16.4%; at 100%: 96.4%) |
| Oracle max staleness | 7 days |
| Oracle starting prices | zkLTC $41.30 · tUSD $1 · tETH $1,371 · tBTC $43,952 (16 Dec 2026 snapshot) |

Hard bounds enforced in code: collateral factor ≤ 90%, close factor 5–90%,
liquidation incentive 1.00–1.50×, reserve factor ≤ 50%, borrow rate ≤ 1000% APR.
A borrow cap of `0` means unlimited (Compound semantics).

Test-token decimals intentionally differ — tUSD 6, tBTC 8, tETH/WzkLTC 18 — to prove
the accounting handles mixed decimals. Market share decimals mirror the underlying.

## Accounting notes

- **Exchange rate** = `(cash + totalBorrows − totalReserves + VIRTUAL_ASSETS) × 1e18 / (totalSupply + VIRTUAL_SHARES)`
  with `VIRTUAL_ASSETS = 1`, `VIRTUAL_SHARES = 1_000_000` (ERC4626-style virtual
  offset). This makes the first-depositor/donation inflation attack unprofitable; a
  regression test (`test_FirstDepositorInflationAttackFails`) proves the victim
  recovers ≥99.9% and the attacker loses money.
- **Rounding:** shares minted and assets redeemed round down; `redeemUnderlying` burns
  shares rounded up so the payout is never below the request; seize shares round down;
  borrow balances truncate (Compound-style) so aggregate borrows always cover the sum
  of individual balances and full repays cannot underflow.
- **Transfers measure actual received amounts** (balance-delta), so fee-on-transfer
  underlyings cannot corrupt accounting. Rebasing underlyings are **not** supported;
  only admin-listed, hook-free ERC20s may be underlyings.
- **Membership:** supplying does not auto-enter a market; call
  `Comptroller.enterMarkets` to use shares as collateral (Compound semantics).
  Borrowing auto-enters the borrowed market. Exiting a market requires a zero borrow
  balance in it.
- **Liveness under a stale oracle:** borrows and liquidations fail closed when prices
  are stale, but repays always work, and debt-free accounts can always redeem, exit,
  and transfer shares (no prices needed when there is no debt).

## Security notes

- Every state-changing external is reentrancy-guarded (markets and the Comptroller's
  state-changing hooks); checks-effects-interactions throughout; `SafeERC20` for all
  token movements; events on every state change.
- Admin powers (testnet trust model): listing markets, collateral factors, borrow
  caps, close factor, liquidation incentive, oracle prices, reserve withdrawal,
  pause/unpause. The pause guardian may pause mint/borrow/transfer/seize but only the
  admin may unpause; repays can never be paused.
- The oracle owner can move prices arbitrarily — acceptable only because this is a
  testnet with valueless tokens. See `AUDIT.md` for the full security review and the
  list of mainnet blockers.

## Development

```bash
forge build
forge test            # 32 tests, all passing
forge test --gas-report
slither . --exclude-dependencies
```

Typical gas (test averages): mint ~109k, redeem ~99k, borrow ~246k,
repayBorrow ~83k, liquidateBorrow ~199k, enterMarkets ~99k.

Deployment: see `DEPLOY.md`. Security review: see `AUDIT.md`.

## Repository layout

```
src/            contracts + interfaces
test/           Foundry test suite (Lending.t.sol)
script/         Deploy.s.sol (full deployment + configuration + optional seeding)
foundry.toml    solc 0.8.26, shanghai EVM, optimizer 200 runs
```
