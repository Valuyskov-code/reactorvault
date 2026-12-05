#!/usr/bin/env bash
# deploy-entry-completion2.sh — the FIX redeploy (04.12, the plan step 4):
# the completion lane v2 WITHOUT a new door (the v3 door 0x49F6099A…
# stays; the client seats are already imported there). The 04.12 seat-count fix
# (EntryPlanned carries the seat count in the event DATA, not topic3)
# ships by redeploying the brain/finisher pair.
#
# WHAT:
#   0. gas bootstrap: A@1597 is thin (0.068 REACT < the ~0.16 deploy
#      bill at 100 gwei) — withdraw 0.2 REACT from the depot (the
#      owner hatch, ReliefFund.sol withdraw) BEFORE the latch;
#   1. precompute the future EntryBrain-2 address (the 1597 nonce latch);
#   2. finisher-2 (4663): constructor pins brain-2 = the precompute;
#   3. brain-2 (1597): the very next A tx on 1597 (mustBe the precompute);
#   4. init() (two ears on finisher-2) — NO 0.3 bootstrap: the depot
#      feeds brain-2 from its first tick (the ward 0.2/0.1);
#   5. depot.addWard(brain-2, floor 0.2 / portion 0.1);
#   6. EntryBase v2c (Base): finisher-2 recipient;
#   7. the finisher-2 callback tank 0.0003 ETH.
#
# REHEARSAL: without RUN_LIVE=1 the script prints balances, the
# precompute and every constructor argument — no tx is signed.
#
# ENV: DEPLOYER_PRIVATE_KEY (A); .env (executor/door/depot). Gas: NO
#      cap (the OOG lesson). Multi-arg casts UNQUOTED (incident #20).
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"
cd "$(dirname "$0")/.."
set -a; source .env; set +a
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
RPC_BASE=${BASE_RPC:-https://mainnet.base.org}
DEPOT=${MAIN_FUND:?MAIN_FUND}
DOOR=${MAIN_FACTORY:?MAIN_FACTORY}
PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585 # the 4663 callback proxy
SPOKE=0xD29C85F15DF544bA632C9E25829fd29d767d7978  # the 4663 Across spoke
USDG=0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168
USDC_BASE=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913 # Base USDC (the live v1 pin)
SPOKE_BASE=0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64 # Base Across spoke
BOOTSTRAP_DEPOT=200000000000000000 # 0.2 REACT off the depot (the 1597 gas bill)
RUN_LIVE=${RUN_LIVE:-0}
PK=${DEPLOYER_PRIVATE_KEY:?set DEPLOYER_PRIVATE_KEY}
A=$(cast wallet address "$PK")

sendM() { cast send "$@" --rpc-url "$RPC_RH" --private-key "$PK" --json 2>/dev/null \
            | python3 -c "import json,sys; r=json.load(sys.stdin); print('  tx', r['transactionHash'][:18]+'…', 'status', r['status'])"; }
sendL() { cast send "$@" --rpc-url "$RPC_MAIN" --private-key "$PK" --json 2>/dev/null \
            | python3 -c "import json,sys; r=json.load(sys.stdin); print('  tx', r['transactionHash'][:18]+'…', 'status', r['status'])"; }
depRH() { forge create "src/$1" --broadcast --rpc-url "$RPC_RH" --private-key "$PK" \
            ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
depL()  { forge create "src/$1" --broadcast --rpc-url "$RPC_MAIN" --private-key "$PK" \
            ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
depB()  { forge create "src/$1" --broadcast --rpc-url "$RPC_BASE" --private-key "$PK" \
            ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
mustBe() { [ "$1" = "$2" ] && echo "  OK $3 = $2" || { echo "STOP: $3 '$1' != '$2'"; exit 1; }; }

echo "== [0] A=$A"
echo "  A@1597=$(cast balance $A --rpc-url $RPC_MAIN) REACT   A@4663=$(cast balance $A --rpc-url $RPC_RH) ETH   A@Base=$(cast balance $A --rpc-url $RPC_BASE) ETH"
echo "  depot=$(cast balance $DEPOT --rpc-url $RPC_MAIN) REACT   basefee1597=$(cast basefee --rpc-url $RPC_MAIN)"

echo "== [0.5] the 1597 gas bootstrap: depot.withdraw(A, $BOOTSTRAP_DEPOT)"
if [ "$RUN_LIVE" = 1 ]; then
  sendL "$DEPOT" 'withdraw(address,uint256)' "$A" "$BOOTSTRAP_DEPOT"
else
  echo "  [dry] cast send $DEPOT 'withdraw(address,uint256)' $A $BOOTSTRAP_DEPOT --rpc-url $RPC_MAIN"
fi

echo "== [1] the brain-2 latch (the 1597 nonce AFTER the withdrawal)"
N=$(cast nonce "$A" --rpc-url "$RPC_MAIN")
BRAIN=$(cast compute-address "$A" --nonce "$N" | awk '{print $NF}')
echo "  brain-2 precompute (nonce $N) = $BRAIN"

echo "== [2] finisher-2 (4663, pins the precomputed brain)"
if [ "$RUN_LIVE" = 1 ]; then
  FIN=$(depRH "EntryFinisher.sol:EntryFinisher" "$BRAIN $PROXY $SPOKE $USDG $DOOR ${MAIN_EXECUTOR:?MAIN_EXECUTOR}")
  mustBe "${#FIN}" "42" "finisher-2 deployed"
else
  FIN="(dry)"
  echo "  [dry] forge create EntryFinisher $BRAIN $PROXY $SPOKE $USDG $DOOR $MAIN_EXECUTOR"
fi
echo "  finisher-2 = $FIN"

echo "== [3] brain-2 (1597, the very next A tx — the latch must hold)"
if [ "$RUN_LIVE" = 1 ]; then
  B=$(depL "EntryBrain.sol:EntryBrain" "$FIN 4663")
  mustBe "$B" "$BRAIN" "brain-2 (the precompute latch)"
else
  echo "  [dry] forge create EntryBrain $FIN 4663  → must land on $BRAIN"
fi

echo "== [4] init (two ears; NO bootstrap — the depot ward feeds it)"
if [ "$RUN_LIVE" = 1 ]; then sendL "$BRAIN" 'init()'; else echo "  [dry] cast send $BRAIN init()"; fi

echo "== [5] the depot ward (floor 0.2 / portion 0.1)"
if [ "$RUN_LIVE" = 1 ]; then
  sendL "$DEPOT" 'addWard(address,uint256,uint256)' "$BRAIN" 200000000000000000 100000000000000000
else
  echo "  [dry] cast send $DEPOT addWard $BRAIN 0.2e18 0.1e18"
fi

echo "== [6] EntryBase v2c (Base, finisher-2 recipient)"
if [ "$RUN_LIVE" = 1 ]; then
  EB=$(depB "EntryBase.sol:EntryBase" "$USDC_BASE $SPOKE_BASE $USDG 4663 $FIN 0")
  mustBe "${#EB}" "42" "EntryBase v2c deployed"
else
  EB="(dry)"
  echo "  [dry] forge create EntryBase $USDC_BASE $SPOKE_BASE $USDG 4663 $FIN 0"
fi
echo "  EntryBase v2c = $EB"

echo "== [7] the finisher-2 callback tank"
if [ "$RUN_LIVE" = 1 ]; then
  sendM "$FIN" --value 0.0003ether
else
  echo "  [dry] cast send $FIN --value 0.0003ether (4663)"
fi

echo "== [8] positive checks"
if [ "$RUN_LIVE" = 1 ]; then
  echo "  brain-2.finisher:"; cast call "$BRAIN" 'finisher()(address)' --rpc-url "$RPC_MAIN"
  echo "  finisher-2 callback sender (the brain):"; cast call "$FIN" '_CALLBACK_SENDER()(address)' --rpc-url "$RPC_RH"
  echo "  depot wardCount:"; cast call "$DEPOT" 'wardCount()(uint256)' --rpc-url "$RPC_MAIN"
  echo "  A@1597 left: $(cast balance $A --rpc-url $RPC_MAIN) (return the leftover to the depot!)"
fi
echo "export MAIN_FINISHER2=$FIN MAIN_ENTRY_BRAIN2=$BRAIN MAIN_ENTRY_V2C=$EB"
echo "NEXT: RUN_LIVE=1 ENTRY_BRAIN=$BRAIN bash script/rh-seed-tapes.sh   (the 9 tapes, idempotent)"
echo "NEXT: verify via the vendor MCP (https://mcp.rnk.dev): subs $BRAIN mainnet (2 ears expected)"
