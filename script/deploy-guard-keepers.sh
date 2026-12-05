#!/usr/bin/env bash
# deploy-guard-keepers.sh — port the proven W2.2 keep-alive pair
# (Watchdog + ReliefFund, the "dog + depot" circuit) to the mainnet
# guard family (1597). PORT, not rewrite: same contracts, new addresses.
#
# WHAT (the W2.2 recipe, deploy-w21-fund.sh + wire-w22.sh):
#   1. latch: watchdog at nonce N, depot at N+1 (precomputed, fed INTO
#      the watchdog constructor — deploy-w22.sh:102 pattern);
#   2. Watchdog(1597, silence 45000, mailbox=depot, reliefFund=depot,
#      watcherAddress=THE BRAIN, 6 topics) — the blacklist ear listens
#      to BlacklistContract(address) — the name from the vendor docs
#      (docs.reactive.network/economy); the W2.2 scripts passed
#      keccak("Blacklisted(address)") — a dead ear, fixed here;
#   3. ReliefFund(owner=A, callbackSender=SYSTEM, watcherRvm=0,
#      system=SYSTEM, dogContract=dog, mailbox=depot, watcher=depot);
#   4. wires: dog.init() (8 subscriptions); depot wards:
#      brain (floor 3, portion 2 REACT) + dog (floor 0.3, portion 0.2);
#      receiver/watcher policies ZEROED (INCIDENTS #11: the depot's own
#      SYSTEM reserves are a dead pocket — it is a plain contract);
#      burnRate calibrated to the measured family burn;
#   5. funding: depot 10.2 REACT (its balance — withdraw() owner exit
#      exists), dog bootstrap 0.3 REACT reserves (its react() burn).
#      03.12 fixes vs the #4 recipe (premortem keeper5, budget facts
#      only — no rule changes): 12 → 10.2 (A@1597 holds 11.79 REACT,
#      the pair deploy + wiring gas ≈ 0.5-0.8 REACT at basefee 100
#      gwei must fit in the same wallet); multi-arg casts unquoted
#      (an incident lesson — the quoted form fails "encode length
#      mismatch", re-verified by the rehearsal decode).
#
# BURN BUDGET (SCSVS G1.9 — refill per period, measured):
#   brain ~2.3/day (patrol 1.77 + TSLA feed ~0.5) + dog ~0.2/day =>
#   10.2 REACT on the depot ≈ 3.9 days; HorizonAlert cries at ≤7 days,
#   the sensor re-checks every 30 min.
#
# Environment: DEPLOYER_PRIVATE_KEY; .env (MAIN_RULES).
# Gas: NO cap (the OOG lesson). RPC quirk: none (direct chain reads).
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"
cd "$(dirname "$0")/.."
set -a; source .env; set +a
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
OMNI=0x8888888888888888888888888888888888888888
BRAIN=${MAIN_RULES:?MAIN_RULES in .env}
PK=${DEPLOYER_PRIVATE_KEY:?set DEPLOYER_PRIVATE_KEY}
A=$(cast wallet address "$PK")

T_CRON10000=$(cast keccak 'Cron10000(uint256)')
T_BLACKLIST=$(cast keccak 'BlacklistContract(address)')   # vendor docs name (W2.2 passed the wrong one)
T_MAILBOX_ALERT=$(cast keccak 'AlertReceived(uint8,uint16,address,uint256,address,uint256)')
T_DOG_FED=$(cast keccak 'DogFed(address,uint256,uint256)')
T_WATCHER_LOW=$(cast keccak 'WatcherLowReserve(address,uint256,uint256)')
T_LOW_FUND=$(cast keccak 'LowFund(uint256,uint256)')

sendM() { cast send "$@" --rpc-url "$RPC_MAIN" --private-key "$PK" --json 2>/dev/null \
            | python3 -c "import json,sys; r=json.load(sys.stdin); print('  tx', r['transactionHash'][:18]+'…', 'status', r['status'])"; }
depW()  { forge create "src/$1" --broadcast --rpc-url "$RPC_MAIN" --private-key "$PK" \
            ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}'; }
mustBe() { [ "$1" = "$2" ] && echo "  ✅ $3 = $2 (precompute matched)" || { echo "❌ $3: '$1' ≠ '$2' — STOP"; exit 1; }; }

echo "== [0] A = $A, brain = $BRAIN, A@1597 = $(cast balance $A --rpc-url $RPC_MAIN) REACT"

echo "== [1] latch: dog at N, depot at N+1"
N=$(cast nonce "$A" --rpc-url "$RPC_MAIN")
DOG=$(cast compute-address "$A" --nonce "$N" --rpc-url "$RPC_MAIN" 2>/dev/null | awk '{print $NF}')
FUND=$(cast compute-address "$A" --nonce "$((N+1))" --rpc-url "$RPC_MAIN" 2>/dev/null | awk '{print $NF}')
echo "  dog N   = $DOG"
echo "  depot N+1 = $FUND"

echo "== [2] deploy the pair (strictly in a row)"
D=$(depW "Watchdog.sol:Watchdog" "1597 45000 $FUND $FUND $BRAIN $T_CRON10000 $T_BLACKLIST $T_MAILBOX_ALERT $T_DOG_FED $T_WATCHER_LOW $T_LOW_FUND")
mustBe "$D" "$DOG" "dog"
F=$(depW "ReliefFund.sol:ReliefFund" "$A $OMNI 0x0000000000000000000000000000000000000000 $OMNI $DOG $FUND $FUND")
mustBe "$F" "$FUND" "depot"

echo "== [3] wires"
sendM "$DOG" 'init()'
sendM "$FUND" 'addWard(address,uint256,uint256)' "$BRAIN" 3000000000000000000 2000000000000000000
sendM "$FUND" 'addWard(address,uint256,uint256)' "$DOG" 300000000000000000 200000000000000000
sendM "$FUND" 'setWatcherPolicy(uint256,uint256,uint256)' 0 0 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
sendM "$FUND" 'setReservePolicy(uint256,uint256)' 0 0
sendM "$FUND" 'setBurnRate(uint256)' 2600000000000000000

echo "== [4] funding (small amounts first — the vendor canon + SCSVS G1.9)"
sendM "$OMNI" 'depositTo(address)' "$DOG" --value 0.3ether
sendM "$FUND" --value 10.2ether

echo "== [5] positive checks (getters, never deploy strings)"
echo "  depot.dogContract() (expect $DOG):"
cast call "$FUND" 'dogContract()(address)' --rpc-url "$RPC_MAIN"
echo "  depot.wardCount() (expect 2):"
cast call "$FUND" 'wardCount()(uint256)' --rpc-url "$RPC_MAIN"
echo "  dog balance: $(cast balance $DOG --rpc-url $RPC_MAIN) REACT"
echo "  depot balance: $(cast balance $FUND --rpc-url $RPC_MAIN) REACT"
echo "  A@1597 remainder: $(cast balance $A --rpc-url $RPC_MAIN) REACT"
echo "  next: verify via the vendor MCP (https://mcp.rnk.dev): subs $DOG mainnet (8 subscriptions expected)"
echo "  next: vendor MCP (https://mcp.rnk.dev): cost $DOG mainnet (burn calibration)"
