#!/usr/bin/env bash
# deploy-entry-completion.sh — the on-chain entry completion lane
# (ADR-ENTRY amendment 03.12; premortem: entry-completion-premortem-0412.md).
#
# WHAT (the address latch, premortem §0):
#   0. precompute the future EntryBrain address on 1597 (nonce N);
#   1. door v3 (4663): GuardSafeFactory v3 (the deposit relay + import);
#   2. finisher (4663): constructor pins brain=the PRECOMPUTED address;
#   3. brain (1597): the very next A tx on 1597 (mustBe the precompute);
#   4. init (two ears on the finisher) + coverDebt-order: bootstrap first;
#   5. wiring: import x2 (client-1 seats) BEFORE the pointer moves,
#      executor.setGuardFactory -> v3, brain#5.setGuardFactory -> v3,
#      unsub the old factory channel, depot.addWard(brain);
#   6. EntryBase v2 (Base): the finisher recipient + (client, level);
#   7. funding: finisher 0.0003 ETH, brain 0.3 REACT (depositTo).
#
# The tape seeding runs AFTER this script: RUN_LIVE=1 ENTRY_BRAIN=<addr>
# bash script/rh-seed-tapes.sh (the seeder is idempotent).
#
# ENV: DEPLOYER_PRIVATE_KEY (the family deployer A); .env (the
#      executor/door/depot/chain endpoints). Gas: NO cap (the OOG
#      lesson). Every multi-arg cast call UNQUOTED (incident #20).
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"
cd "$(dirname "$0")/.."
set -a; source .env; set +a
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
RPC_BASE=${BASE_RPC:-https://mainnet.base.org}
OMNI=0x8888888888888888888888888888888888888888
EXEC=${MAIN_EXECUTOR:?MAIN_EXECUTOR}
DOOR_OLD=${MAIN_FACTORY:?MAIN_FACTORY}
DEPOT=${MAIN_FUND:?MAIN_FUND}
PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585 # the 4663 callback proxy
SPOKE=0xD29C85F15DF544bA632C9E25829fd29d767d7978  # the 4663 Across spoke
USDG=0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168
PM=0x8366a39CC670B4001A1121B8F6A443A643e40951      # the live v4 PoolManager
QUOTER=0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94  # the live V4Quoter
USDC_BASE=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913 # Base USDC (the live v1 pin, chain-verified)
SPOKE_BASE=0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64 # Base Across spoke
GUARD_TOPIC=$(cast keccak 'GuardSafeCreated(address,address,address,address,uint8,uint256,uint256,uint256)')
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

echo "== [0] A=$A  A@1597=$(cast balance $A --rpc-url $RPC_MAIN) REACT  A@4663=$(cast balance $A --rpc-url $RPC_RH) ETH"

echo "== [1] the future brain address (the 1597 nonce latch)"
N=$(cast nonce "$A" --rpc-url $RPC_MAIN)
BRAIN=$(cast compute-address "$A" --nonce "$N" | awk '{print $NF}')
echo "  brain precompute (nonce $N) = $BRAIN"

echo "== [2] door v3 + finisher (4663)"
DOOR=$(depRH "GuardSafeFactory.sol:GuardSafeFactory" "$EXEC $USDG $PM $QUOTER")
mustBe "${#DOOR}" "42" "door v3 deployed"
echo "  door v3 = $DOOR"
FIN=$(depRH "EntryFinisher.sol:EntryFinisher" "$BRAIN $PROXY $SPOKE $USDG $DOOR $EXEC")
mustBe "${#FIN}" "42" "finisher deployed"
echo "  finisher = $FIN"

echo "== [3] brain (1597) — the very next A tx, the latch must hold"
B=$(depL "EntryBrain.sol:EntryBrain" "$FIN 4663")
mustBe "$B" "$BRAIN" "brain (the precompute latch)"

echo "== [4] init + bootstrap (the blacklist-before-funding rule)"
sendL "$BRAIN" 'init()'
sendL "$OMNI" 'depositTo(address)' "$BRAIN" --value 0.3ether

echo "== [5] wiring (client-1 safety FIRST: imports BEFORE the pointers)"
sendM "$DOOR" 'importVault(address)' 0xc2e6421db984690e0e821e29537d91cb01190969
sendM "$DOOR" 'importVault(address)' 0x7eea981adeee84269be1a39cbb9abe81d3c4147d
for V in 0xc2e6421db984690e0e821e29537d91cb01190969 0x7eea981adeee84269be1a39cbb9abe81d3c4147d; do
  K=$(cast call "$DOOR" 'vaultKnown(address)(bool)' "$V" --rpc-url $RPC_RH)
  [ "$K" = "true" ] && echo "  OK imported $V" || { echo "STOP: import failed for $V"; exit 1; }
done
sendM "$EXEC" 'setGuardFactory(address)' "$DOOR"
sendL "${MAIN_RULES:?MAIN_RULES}" 'setGuardFactory(uint256,address)' 4663 "$DOOR"
sendL "${MAIN_RULES}" 'unsubscribe(uint256,address,uint256)' 4663 "$DOOR_OLD" "$GUARD_TOPIC"
sendL "$DEPOT" 'addWard(address,uint256,uint256)' "$BRAIN" 200000000000000000 100000000000000000

echo "== [6] EntryBase v2 (Base)"
EB=$(depB "EntryBase.sol:EntryBase" "$USDC_BASE $SPOKE_BASE $USDG 4663 $FIN 0")
mustBe "${#EB}" "42" "EntryBase v2 deployed"
echo "  EntryBase v2 = $EB"

echo "== [7] the finisher's callback tank"
sendM "$FIN" --value 0.0003ether

echo "== [8] positive checks"
echo "  finisher.brain guard (the callback sender):"
cast call "$FIN" '_CALLBACK_SENDER()(address)' --rpc-url $RPC_RH
echo "  brain.finisher:"
cast call "$BRAIN" 'finisher()(address)' --rpc-url $RPC_MAIN
echo "  door.vaultKnown (client-1 seats):"
cast call "$DOOR" 'vaultKnown(address)(bool)' 0xc2e6421db984690e0e821e29537d91cb01190969 --rpc-url $RPC_RH
echo "  executor.guardFactory:"
cast call "$EXEC" 'guardFactory()(address)' --rpc-url $RPC_RH
echo "NEXT: RUN_LIVE=1 ENTRY_BRAIN=$BRAIN bash script/rh-seed-tapes.sh   (the 9 tapes)"
echo "NEXT: verify via the vendor MCP (https://mcp.rnk.dev): subs $BRAIN mainnet (2 ears expected)"
echo "export MAIN_DOOR_V3=$DOOR MAIN_FINISHER=$FIN MAIN_ENTRY_BRAIN=$BRAIN MAIN_ENTRY_V2=$EB"
