# Deploy runbook — LitVM testnet (LiteForge)

> **Leander** — name locked 16 Dec 2026. X handle registration deferred by owner decision; deploy first.
> This runbook deploys to the **LitVM testnet only** (chain ID 4441). Test tokens have
> no value. The deployer key never leaves your device: the script runs with an
> encrypted Foundry keystore account.

## Phone path (recommended): 5 wallet signatures, no installs

`deploy.html` (repo root; regenerate from `deploy.template.html` after any contract
change) runs the whole deployment from a phone wallet browser:

1. **Deploy `FactoryCore`** — oracle, rate model, comptroller (pause guardian = you).
2. **Deploy `FactoryMarkets`** with 5 zkLTC attached — WzkLTC, tUSD/tETH/tBTC, and the
   4 markets (market admin = you from birth); seed tokens are pre-minted and approved.
3. **`configureAndSeed`** — prices, market listing, collateral factors, borrow caps,
   then seeding (100,000 tUSD / 50 tETH / 5 tBTC / 5 zkLTC; seed shares go to you),
   then ownership of comptroller + oracle is handed to you.
4. **`acceptOwnership`** on the Comptroller.
5. **`acceptOwnership`** on the Oracle.

Measured gas per signature (local EVM, exact page bytecode): 4,732,042 / 12,560,125 /
1,454,169 / 28,333 / 28,276 — total ≈ 18.8M gas (≈0.019 zkLTC at 1 gwei), plus the
recoverable 5 zkLTC seed. LiteForge's effective gas cap is 32M, so every step fits.
The flow is covered by `test/FactoryDeploy.t.sol` (7 tests, incl. a supply/borrow/
repay smoke test) and was simulated end-to-end against a local chain with the page's
exact bytecode and ABIs. The page stores deployed addresses in localStorage, so a
refresh resumes instead of redeploying. Accepting test-token ownership afterwards is
optional (the faucet is public; owner mint was only needed for seeding).

The Foundry path below remains as the fallback and deploys the identical protocol
(same parameters, same seeding).

## What gets deployed

11 contracts, then configuration, then optional liquidity seeding — **40 transactions**
total (measured on a local fork of the exact script):

| Phase | Transactions | What happens |
|---|---|---|
| 1. Core deploys | 3 | `SimplePriceOracle`, `JumpRateModel`, `Comptroller` (+ set pause guardian = 1 more) |
| 2. Token deploys | 4 | `WzkLTC`, `tUSD`, `tETH`, `tBTC` |
| 3. Oracle prices | 4 | setPrice ×4 (zkLTC $41.30, tUSD $1, tETH $1,371, tBTC $43,952 (16 Dec 2026 ~11:46 UTC snapshot)) |
| 4. Market deploys | 4 | markets for zkLTC, tUSD, tETH, tBTC |
| 5. Configuration | 12 | supportMarket ×4, setCollateralFactor ×4, setBorrowCap ×4 |
| 6. Seeding (optional) | 12 | mint+approve+supply for tUSD/tETH/tBTC; wrap+approve+supply 5 zkLTC |

**Estimated gas: 18,430,004 gas total** (actual measured). Fee cost depends on the
network gas price at deploy time:

| Gas price | Total fee |
|---|---|
| 0.1 gwei | ~0.0018 zkLTC |
| 1 gwei | ~0.018 zkLTC |
| 10 gwei | ~0.18 zkLTC |

Plus the 5 zkLTC seed (optional, recoverable — it is supplied liquidity, not a fee).
A wallet holding ~100 testnet zkLTC covers this comfortably.

## Prerequisites

1. **Foundry installed** (`forge`, `cast`). On Android: use Termux with a proot Ubuntu
   (`proot-distro install ubuntu`), then inside it:
   `curl -L https://foundry.paradigm.xyz | bash && foundryup`.
   Any Linux/macOS machine works too.
2. **This repository** on that machine (`~/workspace/vanta` or wherever you cloned it),
   with dependencies: `forge install` (installs `lib/forge-std` and
   `lib/openzeppelin-contracts`).
3. **A testnet wallet** holding zkLTC on LiteForge (faucet: testnet.litvm.com).
   Use a **testnet-only wallet** — never a wallet holding real funds.
4. **Import the wallet into a Foundry keystore** (encrypted; the script never sees a
   plaintext key):

   ```bash
   cast wallet import deployer --interactive
   # paste the testnet wallet's private key, set a keystore password
   cast wallet list   # confirm "deployer" exists
   ```

   Note your deployer address — you need it for `--sender` below.

## Deploy (you sign 40 transactions)

First, update the starting oracle prices in `script/Deploy.s.sol` (`PRICE_ZKLTC`,
`PRICE_ETH`, `PRICE_BTC`) to near-market values if you want realistic testnet prices.
Then run:

```bash
cd ~/workspace/vanta
forge build
forge script script/Deploy.s.sol \
  --rpc-url https://rpc.testnet.liteforge.zeeve.net/ \
  --account deployer \
  --sender <YOUR_DEPLOYER_ADDRESS> \
  --broadcast
```

You will be asked for the keystore password once; Foundry then sends the 40
transactions in order (each is signed locally by the keystore). The script prints all
contract addresses at the end — **save them** (they are also in
`broadcast/Deploy.s.sol/4441/run-latest.json`).

Optional environment variables (set before the command):

- `PAUSE_GUARDIAN=<address>` — separate pause guardian (default: deployer).
- `SEED_LIQUIDITY=false` — skip seeding (markets start empty).
- `SEED_ZKLTC=<wei>` — native zkLTC to wrap+supply as seed (default `5e18` = 5 zkLTC).

Dry-run first (no transactions sent): drop `--broadcast` and check the simulation
output ends with "Script ran successfully".

## Post-deploy verification

Check the deployment on the explorer: https://explorer.testnet.liteforge.zeeve.net/
(search each contract address; confirm bytecode exists and creation tx succeeded).

Then verify configuration with `cast` (replace addresses with yours):

```bash
RPC=https://rpc.testnet.liteforge.zeeve.net/
COMP=<Comptroller address>
MUSD=<tUSD market address>

# 4 markets listed
cast call $COMP "getAllMarkets()(address[])" --rpc-url $RPC

# tUSD market: listed=true, collateralFactor=0.85e18, borrowCap=1e12, decimals=6
cast call $COMP "markets(address)(bool,uint256,uint256,uint8)" $MUSD --rpc-url $RPC

# seeded tUSD liquidity present (expect 100000000000 = 100,000 tUSD)
cast call $MUSD "getCashPrior()(uint256)" --rpc-url $RPC

# oracle price readable (expect 1e18)
cast call <Oracle address> "getUnderlyingPrice(address)(uint256)" $MUSD --rpc-url $RPC
```

Smoke test with a second wallet: claim tUSD from the faucet
(`cast send <tUSD> "faucet()" --account deployer --rpc-url $RPC`), supply it, enter
the market, borrow a small amount, repay. Every step should succeed; the unit tests in
`test/Lending.t.sol` cover these flows exhaustively.

Optional but recommended: verify contract source on the explorer
(`forge verify-contract <address> src/Market.sol:Market --chain-id 4441 ...` if the
explorer supports it) so users can read the code.

## Operating the deployment

- **Refresh oracle prices at least weekly.** Prices go stale after 7 days
  (`maxStaleness`); borrows and liquidations then pause (repays and debt-free exits
  keep working). Refresh with:

  ```bash
  cast send <Oracle> "setPrices(address[],uint256[])" \
    "[<WzkLTC>,<tUSD>,<tETH>,<tBTC>]" "[<zkLTC price>,1000000000000000000,<ETH price>,<BTC price>]" \
    --account deployer --rpc-url $RPC
  ```

  Prices are USD per whole token × 1e18 (e.g. zkLTC at $85.50 → `85500000000000000000`).

- **Pause in an emergency** (guardian or admin): `setMintPaused`, `setBorrowPaused`,
  `setTransferPaused`, `setSeizePaused` on the Comptroller. Only the admin can
  unpause. Repays are never pausable.
- **Reserves:** interest accumulates 10% to reserves; withdraw with
  `Market.reduceReserves(amount)` (admin).
- **Parameter changes:** collateral factors, caps, close factor, and liquidation
  incentive are admin-settable on the Comptroller (bounded in code). Lowering a
  collateral factor can instantly make accounts liquidatable — announce changes.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `PriceStale` on borrow/liquidate | Oracle price older than 7 days — refresh prices (above) |
| `PriceNotSet` | Market listed before its price was set — call `setPrice` for the underlying |
| `InsufficientCash` on redeem/borrow | Market liquidity is fully lent out — wait for repays or seed more |
| `BorrowCapExceeded` | Market borrow cap reached — admin raises cap or borrowers repay |
| Script fails at seeding wrap | Deployer balance < `SEED_ZKLTC` — top up from faucet or set `SEED_ZKLTC=0` |
