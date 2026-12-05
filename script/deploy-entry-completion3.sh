#!/bin/bash
# deploy-entry-completion3.sh — the fault-tolerant completion lane v3.
#
# The 05.12 queue fix ships live: finisher-3 frees a consumed arrival
# slot (the queue is a concurrency guard, not a lifetime entry cap -
# the live level-2 incident, tx 0xf08a3907, proved a third client
# entry could never arrive on finisher-2). The lane mirrors the 04.12
# v2 trio (precompute-latched brain, two ears, depot ward, entry
# door, callback tank) PLUS the brain bootstrap 0.1 REACT at deploy -
# the 04.12 lesson: an entry racing the depot's first patrol tick
# puts a zero-reserve brain into silent debt.
#
#   1. precompute brain-3 (the next A@1597 nonce);
#   2. finisher-3 (4663): the queue-fix code, pins brain-3;
#   3. brain-3 (1597): the very next A tx (mustBe the precompute);
#   4. brain-3.init() - the two ears on finisher-3;
#   5. the depot ward (floor 0.2 / portion 0.1);
#   6. brain-3 bootstrap 0.1 REACT (the debt mine defused at birth);
#   7. EntryBase v2e (Base): finisher-3 recipient;
#   8. finisher-3 callback tank 0.0003 ETH.
#
# REHEARSAL: without RUN_LIVE=1 prints every address and argument.
#
# ENV: DEPLOYER_PRIVATE_KEY (A); .env (executor/door/depot).
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"
cd "$(dirname "$0")/.."
set -a; source .env 2>/dev/null || true; set +a
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
RPC_BASE=${BASE_RPC:-https://mainnet.base.org}
DEPOT=${MAIN_FUND:?MAIN_FUND}
DOOR=${MAIN_FACTORY:?MAIN_FACTORY}
DUTY=${MAIN_EXECUTOR:?MAIN_EXECUTOR}
PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585
SPOKE=0xD29C85F15DF544bA632C9E25829fd29d767d7978
USDG=0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168
USDC_BASE=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
SPOKE_BASE=0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64
BOOTSTRAP_DEPOT=200000000000000000    # 0.2 REACT: the 1597 gas bill
BOOTSTRAP_BRAIN=100000000000000000    # 0.1 REACT: the debt-mine defusal

PK=${DEPLOYER_PRIVATE_KEY:?DEPLOYER_PRIVATE_KEY}
A=$(cast wallet address "$PK")
echo "== [0] A=$A"
echo "  A@1597=$(cast balance $A --rpc-url $RPC_MAIN) REACT  A@4663=$(cast balance $A --rpc-url $RPC_RH) ETH  A@Base=$(cast balance $A --rpc-url $RPC_BASE) ETH"
echo "  depot=$(cast balance $DEPOT --rpc-url $RPC_MAIN) REACT"

depL()  { forge create "$1" --broadcast --rpc-url "$RPC_MAIN" --private-key "$PK" ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
depRH() { forge create "$1" --broadcast --rpc-url "$RPC_RH" --private-key "$PK" ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
depB()  { forge create "$1" --broadcast --rpc-url "$RPC_BASE" --private-key "$PK" ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
mustBe() { [ "$1" = "$2" ] && echo "  OK $3 = $2" || { echo "STOP: $3 '$1' != '$2'"; exit 1; }; }
sendL() { cast send "$@" --rpc-url "$RPC_MAIN" --private-key "$PK" --json 2>/dev/null | python3 -c "import json,sys; r=json.load(sys.stdin); print('  tx', r['transactionHash'][:18]+'…', r['status'])"; }
sendM() { cast send "$@" --rpc-url "$RPC_RH" --private-key "$PK" --json 2>/dev/null | python3 -c "import json,sys; r=json.load(sys.stdin); print('  tx', r['transactionHash'][:18]+'…', r['status'])"; }

echo "== [1] the 1597 gas bootstrap FIRST (the withdraw consumes a nonce)"
if [ "${RUN_LIVE:-0}" = 1 ]; then
  sendL "$DEPOT" 'withdraw(address,uint256)' "$A" "$BOOTSTRAP_DEPOT"
else
  echo "  [dry] depot.withdraw(A, $BOOTSTRAP_DEPOT)"
fi

echo "== [2] precompute brain-3 (the 1597 nonce latch - the NEXT nonce now)"
N1597=$(cast nonce "$A" --rpc-url "$RPC_MAIN")
BRAIN=$(cast compute-address "$A" --nonce "$N1597" | awk '{print $NF}')
echo "  brain-3 precompute = $BRAIN (nonce $N1597)"

echo "== [3] finisher-3 (4663): the queue-fix code, pins brain-3"
if [ "${RUN_LIVE:-0}" = 1 ]; then
  FIN=$(depRH "EntryFinisher.sol:EntryFinisher" "$BRAIN $PROXY $SPOKE $USDG $DOOR $DUTY")
  mustBe "${#FIN}" "42" "finisher-3 deployed"
else
  FIN="(dry)"
  echo "  [dry] forge create EntryFinisher $BRAIN $PROXY $SPOKE $USDG $DOOR $DUTY"
fi
echo "  finisher-3 = $FIN"

echo "== [4] brain-3 (1597): the VERY NEXT A@1597 tx (mustBe the precompute)"
if [ "${RUN_LIVE:-0}" = 1 ]; then
  sendL "$DEPOT" 'withdraw(address,uint256)' "$A" "$BOOTSTRAP_DEPOT"
  B3=$(depL "EntryBrain.sol:EntryBrain" "$FIN 4663")
  mustBe "$B3" "$BRAIN" "brain-3 landed on the precompute"
else
  echo "  [dry] forge create EntryBrain $FIN 4663 -> must land on $BRAIN"
fi

echo "== [4] init (the two ears on finisher-3)"
if [ "${RUN_LIVE:-0}" = 1 ]; then sendL "$BRAIN" 'init()'; else echo "  [dry] cast send $BRAIN init()"; fi

echo "== [5] the depot ward (floor 0.2 / portion 0.1)"
if [ "${RUN_LIVE:-0}" = 1 ]; then
  sendL "$DEPOT" 'addWard(address,uint256,uint256)' "$BRAIN" 200000000000000000 100000000000000000
else
  echo "  [dry] cast send $DEPOT addWard $BRAIN 0.2e18 0.1e18"
fi

echo "== [6] brain-3 bootstrap 0.1 REACT (the debt mine defused at birth)"
if [ "${RUN_LIVE:-0}" = 1 ]; then
  sendL 0x8888888888888888888888888888888888888888 'depositTo(address)' "$BRAIN" --value "$BOOTSTRAP_BRAIN" 2>/dev/null \
    || sendL "$BRAIN" 'depositTo()' --value "$BOOTSTRAP_BRAIN"
else
  echo "  [dry] SYSTEM.depositTo($BRAIN, $BOOTSTRAP_BRAIN)"
fi

echo "== [7] EntryBase v2e (Base, finisher-3 recipient)"
if [ "${RUN_LIVE:-0}" = 1 ]; then
  EB=$(depB "EntryBase.sol:EntryBase" "$USDC_BASE $SPOKE_BASE $USDG 4663 $FIN 0")
  mustBe "${#EB}" "42" "EntryBase v2e deployed"
else
  EB="(dry)"
  echo "  [dry] forge create EntryBase $USDC_BASE $SPOKE_BASE $USDG 4663 $FIN 0"
fi
echo "  EntryBase v2e = $EB"

echo "== [8] the finisher-3 callback tank"
if [ "${RUN_LIVE:-0}" = 1 ]; then
  sendM "$FIN" --value 0.0003ether
else
  echo "  [dry] cast send $FIN --value 0.0003ether (4663)"
fi
echo "== done: finisher-3=$FIN brain-3=$BRAIN entry-v2e=$EB"
