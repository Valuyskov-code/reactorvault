#!/usr/bin/env bash
# deploy-refuel-crank.sh — THE MAINNET AUTO-FAUCET (04.12 evening, the
# "full autonomy" closing piece): RefuelConverter (1597, the horizon
# ear) + RefuelBuyer (Base, the swap+bridge hand). The outer fuel loop:
# the depot's HorizonAlert -> the converter's callback -> the buyer
# converts the USDC float to wREACT (Uniswap v4) and bridges it via the
# Reactive Token Portal -> native REACT lands at the depot. The path is
# proven live by the 04.12 micro-probe ($1.56 in, 842.85 REACT out).
#
# WHAT (the deploy order breaks the circular dependency by precompute):
#   1. precompute the buyer's future Base address (the next A nonce);
#   2. converter (1597): constructor pins buyer = the precompute;
#   3. init (the horizon ear) + the SYSTEM bootstrap 0.15 REACT;
#   4. buyer (Base): constructor pins the converter + the Base callback
#      proxy (0xCc780DdE…, the official table) — the next A tx must
#      land on the precompute, byte for byte;
#   5. positive checks (the immutable pair).
#
# Funding (separate, after this script): the buyer's USDC float + a
# hair of ETH for the bridge fees, then the live run (refuelNow).
#
# REHEARSAL: without RUN_LIVE=1 the script prints balances, the
# precompute and every constructor argument — no tx is signed.
# ENV: DEPLOYER_PRIVATE_KEY (A); .env. Gas: NO cap (the OOG lesson).
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"
cd "$(dirname "$0")/.."
set -a; source .env; set +a
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_BASE=${BASE_RPC:-https://mainnet.base.org}
RUN_LIVE=${RUN_LIVE:-0}
PK=${DEPLOYER_PRIVATE_KEY:?set DEPLOYER_PRIVATE_KEY}
A=$(cast wallet address "$PK")
PROXY_BASE=0xCc780DdE33f56f55dE778D42c930959374a4a068 # the official Base callback proxy
USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
WREACT=0xeDAcC73AE9f73235934f72a43388404E4a2C4A24
PM=0x498581ff718922c3f8e6a244956af099b2652b2b # the Uniswap v4 PoolManager (Base)
BRIDGE=0xe68eAD313A33A78E0B00e25aE22800D4455cd5C8
DEPOT=${MAIN_FUND:?MAIN_FUND}
CAP=2000000 # $2 per run (the float's pace)

sendL() { cast send "$@" --rpc-url "$RPC_MAIN" --private-key "$PK" --json 2>/dev/null \
            | python3 -c "import json,sys; r=json.load(sys.stdin); print('  tx', r['transactionHash'][:18]+'…', 'status', r['status'])"; }
depL()  { forge create "src/$1" --broadcast --rpc-url "$RPC_MAIN" --private-key "$PK" \
            ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
depB()  { forge create "src/$1" --broadcast --rpc-url "$RPC_BASE" --private-key "$PK" \
            ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
mustBe() { [ "$1" = "$2" ] && echo "  OK $3 = $2" || { echo "STOP: $3 '$1' != '$2'"; exit 1; }; }

echo "== [0] A=$A"
echo "  A@1597=$(cast balance $A --rpc-url $RPC_MAIN) REACT   A@Base=$(cast balance $A --rpc-url $RPC_BASE) ETH   depot=$(cast balance $DEPOT --rpc-url $RPC_MAIN) REACT"

echo "== [1] the buyer's future Base address (the next A nonce there)"
NB=$(cast nonce "$A" --rpc-url "$RPC_BASE")
BUYER=$(cast compute-address "$A" --nonce "$NB" | awk '{print $NF}')
echo "  buyer precompute (Base nonce $NB) = $BUYER"

echo "== [2] the converter (1597, pins the precompute)"
if [ "$RUN_LIVE" = 1 ]; then
  CONV=$(depL "RefuelConverter.sol:RefuelConverter" "$BUYER 8453 $DEPOT")
  mustBe "${#CONV}" "42" "converter deployed"
else
  CONV="(dry)"
  echo "  [dry] forge create RefuelConverter $BUYER 8453 $DEPOT"
fi
echo "  converter = $CONV"

echo "== [3] init (the horizon ear) + the SYSTEM bootstrap"
if [ "$RUN_LIVE" = 1 ]; then
  sendL "$CONV" 'init()'
  sendL 0x8888888888888888888888888888888888888888 'depositTo(address)' "$CONV" --value 150000000000000000
else
  echo "  [dry] cast send $CONV init(); depositTo 0.15 REACT"
fi

echo "== [4] the buyer (Base, the next A tx — the latch must hold)"
if [ "$RUN_LIVE" = 1 ]; then
  B=$(depB "RefuelBuyer.sol:RefuelBuyer" "$PROXY_BASE $CONV $USDC $WREACT $PM $BRIDGE $DEPOT $CAP")
  mustBe "$B" "$BUYER" "buyer (the precompute latch)"
else
  echo "  [dry] forge create RefuelBuyer $PROXY_BASE $CONV $USDC $WREACT $PM $BRIDGE $DEPOT $CAP"
  echo "        → must land on $BUYER"
fi

echo "== [5] positive checks"
if [ "$RUN_LIVE" = 1 ]; then
  echo "  buyer.depot:"; cast call "$B" 'depot()(address)' --rpc-url "$RPC_BASE"
  echo "  buyer._CALLBACK_SENDER (the converter):"; cast call "$B" '_CALLBACK_SENDER()(address)' --rpc-url "$RPC_BASE"
  echo "  converter.initialized:"; cast call "$CONV" 'initialized()(bool)' --rpc-url "$RPC_MAIN"
  echo "  converter.triggerLevel:"; cast call "$CONV" 'triggerLevel()(uint8)' --rpc-url "$RPC_MAIN"
fi
echo "export REFUEL_CONVERTER=$CONV REFUEL_BUYER=${B:-$BUYER}"
echo "NEXT: fund the buyer (USDC float + ETH fees), then refuelNow() — the live run"
echo "NEXT: verify via the vendor MCP (https://mcp.rnk.dev): subs $CONV mainnet (1 ear expected)"
