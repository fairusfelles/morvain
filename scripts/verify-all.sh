#!/usr/bin/env bash
# Verify every Morvain contract source on the LiteForge explorer (Blockscout).
# Run AFTER the phone deploy finishes. Fill in the deployed addresses first:
# the deploy page lists them at the end (screenshot them), or read them from
# the factories:
#   cast call <FactoryCore> "comptroller()(address)" --rpc-url $RPC
#   cast call <FactoryCore> "oracle()(address)" --rpc-url $RPC
#   cast call <FactoryCore> "rateModel()(address)" --rpc-url $RPC
#   cast call <FactoryMarkets> "wzkltc()(address)" --rpc-url $RPC   (tUSD/tETH/tBTC, mZKLTC/mUSD/mETH/mBTC likewise)
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"

RPC=https://rpc.testnet.liteforge.zeeve.net/
VERIFIER_URL=https://explorer.testnet.liteforge.zeeve.net/api/

# --- fill these in after deploy ---
CORE=${CORE:?set CORE=<FactoryCore address>}
MARKETS=${MARKETS:?set MARKETS=<FactoryMarkets address>}
DEPLOYER=${DEPLOYER:?set DEPLOYER=<your deployer address>}

COMP=$(cast call "$CORE" "comptroller()(address)" --rpc-url "$RPC")
ORACLE=$(cast call "$CORE" "oracle()(address)" --rpc-url "$RPC")
RATE=$(cast call "$CORE" "rateModel()(address)" --rpc-url "$RPC")
WZKLTC=$(cast call "$MARKETS" "wzkltc()(address)" --rpc-url "$RPC")
TUSD=$(cast call "$MARKETS" "tUSD()(address)" --rpc-url "$RPC")
TETH=$(cast call "$MARKETS" "tETH()(address)" --rpc-url "$RPC")
TBTC=$(cast call "$MARKETS" "tBTC()(address)" --rpc-url "$RPC")
MZ=$(cast call "$MARKETS" "mZKLTC()(address)" --rpc-url "$RPC")
MUSD=$(cast call "$MARKETS" "mUSD()(address)" --rpc-url "$RPC")
METH=$(cast call "$MARKETS" "mETH()(address)" --rpc-url "$RPC")
MBTC=$(cast call "$MARKETS" "mBTC()(address)" --rpc-url "$RPC")

v() { # addr contract [constructor-args]
  echo "== $2 @ $1"
  if [ $# -ge 3 ]; then
    forge verify-contract "$1" "$2" --chain-id 4441 --verifier blockscout \
      --verifier-url "$VERIFIER_URL" --constructor-args "$3" --watch || true
  else
    forge verify-contract "$1" "$2" --chain-id 4441 --verifier blockscout \
      --verifier-url "$VERIFIER_URL" --watch || true
  fi
}

v "$CORE"    src/FactoryCore.sol:FactoryCore
v "$MARKETS" src/FactoryMarkets.sol:FactoryMarkets "$(cast abi-encode 'constructor(address)' "$CORE")"
v "$ORACLE"  src/SimplePriceOracle.sol:SimplePriceOracle
v "$RATE"    src/JumpRateModel.sol:JumpRateModel
v "$COMP"    src/Comptroller.sol:Comptroller
v "$WZKLTC"  src/WzkLTC.sol:WzkLTC
v "$TUSD"    src/TestToken.sol:TestToken "$(cast abi-encode 'constructor(string,string,uint8,uint256,uint256,address)' 'Test USD' tUSD 6 10000000000 3600 "$MARKETS")"
v "$TETH"    src/TestToken.sol:TestToken "$(cast abi-encode 'constructor(string,string,uint8,uint256,uint256,address)' 'Test Ether' tETH 18 10000000000000000000 3600 "$MARKETS")"
v "$TBTC"    src/TestToken.sol:TestToken "$(cast abi-encode 'constructor(string,string,uint8,uint256,uint256,address)' 'Test Bitcoin' tBTC 8 100000000 3600 "$MARKETS")"
v "$MZ"      src/Market.sol:Market "$(cast abi-encode 'constructor(address,address,address,uint256,string,string,address)' "$WZKLTC" "$COMP" "$RATE" 100000000000000000 'Lending zkLTC' lmZKLTC "$DEPLOYER")"
v "$MUSD"    src/Market.sol:Market "$(cast abi-encode 'constructor(address,address,address,uint256,string,string,address)' "$TUSD" "$COMP" "$RATE" 100000000000000000 'Lending tUSD' lmUSD "$DEPLOYER")"
v "$METH"    src/Market.sol:Market "$(cast abi-encode 'constructor(address,address,address,uint256,string,string,address)' "$TETH" "$COMP" "$RATE" 100000000000000000 'Lending tETH' lmETH "$DEPLOYER")"
v "$MBTC"    src/Market.sol:Market "$(cast abi-encode 'constructor(address,address,address,uint256,string,string,address)' "$TBTC" "$COMP" "$RATE" 100000000000000000 'Lending tBTC' lmBTC "$DEPLOYER")"

echo "Done. Check each address on https://explorer.testnet.liteforge.zeeve.net/ — verified contracts show a green check and readable source."
