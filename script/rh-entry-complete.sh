#!/usr/bin/env bash
# rh-entry-complete.sh — THE COMPLETION AGENT (ADR-ENTRY §9: "the
# project acts for the client"). One run finishes an entry: the rank
# off the chain picks the assets, the presets off the door size the
# seats, the door's own exchange plugins buy, the client-owned vaults
# receive the deposits. The operator's hands compute NOTHING — every
# number is a chain read; the agent is deterministic code.
#
# Today this agent is a script (the hackathon MVP); the roadmap
# ([revisit], ADR-ENTRY §9) is the on-chain completion contract —
# blocked for now by the data boundary: the rank's inputs (the tapes)
# live on 1597, the completion executes on 4663, a cross-chain read
# needs the order-message path designed first.
#
# The flow (level -> the algorithm's top-N):
#   1. the rank: script/rh-entry-rank.sh (chain-only inputs, the door
#      enumerated, the tie band by the door's yields)
#   2. per seat: split the capital equally; pocket = tariff × G + $0.5
#      (the executor's LIVE tariff, the level's gapMonths — both chain
#      reads); buy = tradable × target × volScale (the door's numbers)
#   3. createGuardSafeFor (the PROJECT key: the vault's owner is the
#      CLIENT) — the factory deploys the per-asset adapter itself
#   4. the bootstrap buy through the door's adapter (the CLIENT key:
#      their money, their trade), minOut from the live feed × 0.95
#   5. the deposits (the CLIENT key): the stable + the bought asset
#   6. verify: the vaults' balances, the brain's armed rules
#
# REHEARSAL FIRST (the W3 canon): without RUN_LIVE=1 everything is
# ECHOED, every number still computed off the chain — the rehearsal
# IS the computation check.
#
# Usage:  rh-entry-complete.sh <level 1|2|3> <client-address> [usdg-amount]
#         (the amount defaults to the client's LIVE USDG balance)
# Env:    MAIN_FACTORY, MAIN_RULES, MAIN_EXECUTOR, MAIN_RPC, RH_RPC;
#         PROJECT_KEY (the completion agent's, for createGuardSafeFor);
#         CLIENT_KEY (the client's, for the buys and deposits);
#         RUN_LIVE=1 to execute.
#
# NOTE: a fresh entry only — re-running creates NEW vaults (the door
#       has no client-index; the vault registry is append-only).
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"

LEVEL=${1:?level 1|2|3}
CLIENT=${2:?client address}
AMOUNT_ARG=${3:-0}
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
FACTORY=${MAIN_FACTORY:?set MAIN_FACTORY}
BRAIN=${MAIN_RULES:?set MAIN_RULES}
EXEC=${MAIN_EXECUTOR:?set MAIN_EXECUTOR}
RUN_LIVE=${RUN_LIVE:-0}
PROJECT_KEY=${PROJECT_KEY:?set PROJECT_KEY (the completion agent)}
CLIENT_KEY=${CLIENT_KEY:?set CLIENT_KEY (the client)}
USDG=0x5fc5360d0400a0fd4f2af552add042d716f1d168
GUARD_TOPIC=0xe509bffd4c812efe9999b15a073d55254016ebe766dd1d4abca949909111ffc3
SLIPPAGE=95 # percent of the feed price (the demo-scale ADR tradeoff)

case "$LEVEL" in
  1) DEFAULTN=2; FASTDAYS=10 ;;
  2) DEFAULTN=3; FASTDAYS=15 ;;
  3) DEFAULTN=2; FASTDAYS=20 ;;
  *) echo "level must be 1|2|3" >&2; exit 1 ;;
esac

# every send is echoed in rehearsal, executed in live
p_send() { # <label> <key> <contract> <sig> <args...>
  local label=$1 key=$2 to=$3 sig=$4; shift 4
  if [ "$RUN_LIVE" = 1 ]; then
    local out
    out=$(cast send "$to" "$sig" "$@" --private-key "$key" --rpc-url "$RPC_RH" --json 2>/dev/null)
    printf '%s' "$out" | python3 -c "import json,sys; r=json.load(sys.stdin); print('  $label: tx', r['transactionHash'][:16]+'…', r['status'])"
  else
    echo "  [dry] $label: cast send $to $sig $*"
  fi
}

echo "== [0] the client's capital (a chain read)"
AMOUNT=$AMOUNT_ARG
if [ "$AMOUNT" = "0" ]; then
  AMOUNT=$(cast call "$USDG" 'balanceOf(address)(uint256)' "$CLIENT" --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}' || true)
fi
[ -n "$AMOUNT" ] && [ "$AMOUNT" -gt 0 ] 2>/dev/null || { echo "the client holds no USDG" >&2; exit 1; }
echo "  client $CLIENT holds $AMOUNT USDG (level $LEVEL, top-$DEFAULTN by the algorithm)"

echo "== [1] the rank (chain-only, the door enumerated)"
RANK_OUT=$(bash "$(dirname "$0")/rh-entry-rank.sh" "$LEVEL" 2>/dev/null | grep -E '^[0-9]+\. ' || true)
[ -n "$RANK_OUT" ] || { echo "the rank returned no candidates" >&2; exit 1; }
echo "$RANK_OUT" | sed 's/^/  /'
N=$(echo "$RANK_OUT" | wc -l)
[ "$N" -le "$DEFAULTN" ] || N=$DEFAULTN

echo "== [2] the sizing (every number off the chain)"
TARIFF=$(cast call "$EXEC" 'dutyTariffWei()(uint256)' --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
# the door's spectrumOf carries (active, feed, fee, ts, band, scale, yield);
# riskLevelOf carries the preset incl. target and gapMonths
read_level() { cast call "$FACTORY" 'riskLevelOf(uint8)(bool,uint64,uint64,uint64,uint64,uint64,uint64,uint64,uint64)' "$LEVEL" --rpc-url "$RPC_RH" 2>/dev/null | tr '\n' ' ' | sed 's/\[[^]]*\]//g'; }
LEVEL_LINE=$(read_level)
TARGET=$(echo "$LEVEL_LINE" | awk '{print $5}')
GAP10=$(echo "$LEVEL_LINE" | awk '{print $9}')
POCKET=$(python3 -c "print($TARIFF * $GAP10 // 10 + 500_000)")
SPLIT=$(python3 -c "print($AMOUNT // $N)")
TRADABLE=$(python3 -c "print($SPLIT - $POCKET)")
echo "  tariff=$TARIFF wei/mo gapMonths10=$GAP10 pocket=$POCKET; split=$SPLIT tradable=$TRADABLE per seat"

declare -a ASSETS FEEDS SCALES BUYUSD
i=0
while read -r line; do
  TICKER=$(echo "$line" | awk '{print $2}')
  # the door's list maps the ticker (symbol) back to the asset address
  COUNT=$(cast call "$FACTORY" 'spectrumCount()(uint256)' --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
  FOUND=""
  for j in $(seq 0 $((COUNT-1))); do
    A=$(cast call "$FACTORY" 'spectrumList(uint256)(address)' "$j" --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
    SYM=$(cast call "$A" 'symbol()(string)' --rpc-url "$RPC_RH" 2>/dev/null | tr -d '"' | awk '{print $1}')
    if [ "$SYM" = "$TICKER" ]; then
      L=$(cast call "$FACTORY" 'spectrumOf(address)(bool,address,uint24,int24,uint8,uint16,uint16)' "$A" --rpc-url "$RPC_RH" 2>/dev/null | tr '\n' ' ' | sed 's/\[[^]]*\]//g')
      FD=$(echo "$L" | awk '{print $2}'); SC=$(echo "$L" | awk '{print $6}')
      if [ "$(echo "$L" | awk '{print $5}')" = "$LEVEL" ]; then FOUND="$A"; ASSETS[$i]="$A"; FEEDS[$i]="$FD"; SCALES[$i]="$SC"; break; fi
    fi
  done
  [ -n "$FOUND" ] || { echo "  ⚠ $TICKER not found in the door's level-$LEVEL list — skipped" >&2; continue; }
  PRICE=$(cast call "${FEEDS[$i]}" 'latestAnswer()(int256)' --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
  BUYUSD[$i]=$(python3 -c "print($TRADABLE * $TARGET * ${SCALES[$i]} // 10_000 // 10_000)")
  MINOUT[$i]=$(python3 -c "print(int(${BUYUSD[$i]} * 1e12 / ($PRICE / 1e8) * $SLIPPAGE / 100))")
  echo "  seat $((i+1)): $TICKER ${ASSETS[$i]} scale=${SCALES[$i]} buy=${BUYUSD[$i]} USDG minOut=${MINOUT[$i]} wei (feed $PRICE)"
  i=$((i+1))
done <<< "$RANK_OUT"
SEATS=$i
[ "$SEATS" -gt 0 ] || { echo "no seats resolved" >&2; exit 1; }

echo "== [3] the door creates the client's vaults (the project key)"
declare -a VAULTS
for i in $(seq 0 $((SEATS-1))); do
  if [ "$RUN_LIVE" = 1 ]; then
    OUT=$(cast send "$FACTORY" 'createGuardSafeFor(address,address,uint8)' "$CLIENT" "${ASSETS[$i]}" "$LEVEL" \
      --private-key "$PROJECT_KEY" --rpc-url "$RPC_RH" --json 2>/dev/null)
    TXH=$(printf '%s' "$OUT" | python3 -c "import json,sys; r=json.load(sys.stdin); print(r['transactionHash'])")
    printf '%s' "$OUT" | python3 -c "import json,sys; r=json.load(sys.stdin); print('  createGuardSafeFor: tx', r['transactionHash'][:16]+'…', r['status'])"
    VAULTS[$i]=$(cast receipt "$TXH" --rpc-url "$RPC_RH" --json 2>/dev/null | python3 -c "
import json,sys
r = json.load(sys.stdin)
for lg in r.get('logs', []):
    t = lg.get('topics', [])
    if len(t) >= 3 and t[0] == '$GUARD_TOPIC':
        print('0x' + t[2][-40:]); break")
  else
    VAULTS[$i]="0xdry$((i))"
    echo "  [dry] createGuardSafeFor($CLIENT, ${ASSETS[$i]}, $LEVEL) -> vault ${VAULTS[$i]}"
  fi
done

echo "== [4] the bootstrap buys through the door's adapters (the client key)"
for i in $(seq 0 $((SEATS-1))); do
  ADAPTER=$(cast call "$FACTORY" 'adapterOf(address)(address)' "${ASSETS[$i]}" --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
  p_send "approve USDG->adapter" "$CLIENT_KEY" "$USDG" 'approve(address,uint256)' "$ADAPTER" "${BUYUSD[$i]}"
  p_send "buy ${ASSETS[$i]}" "$CLIENT_KEY" "$ADAPTER" 'swap(address,address,uint256,uint256)' "$USDG" "${ASSETS[$i]}" "${BUYUSD[$i]}" "${MINOUT[$i]}"
done

echo "== [5] the deposits (the client key)"
for i in $(seq 0 $((SEATS-1))); do
  V=${VAULTS[$i]}
  STABLE=$(python3 -c "print($SPLIT - ${BUYUSD[$i]})")
  if [ "$RUN_LIVE" = 1 ]; then
    BOUGHT=$(cast call "${ASSETS[$i]}" 'balanceOf(address)(uint256)' "$CLIENT" --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
  else
    BOUGHT="(the bought balance)"
  fi
  p_send "approve USDG->vault" "$CLIENT_KEY" "$USDG" 'approve(address,uint256)' "$V" "$STABLE"
  p_send "depositStable" "$CLIENT_KEY" "$V" 'depositStable(uint256)' "$STABLE"
  p_send "approve asset->vault" "$CLIENT_KEY" "${ASSETS[$i]}" 'approve(address,uint256)' "$V" "$BOUGHT"
  p_send "depositAsset" "$CLIENT_KEY" "$V" 'depositAsset(uint256)' "$BOUGHT"
done

echo "== [6] verification"
if [ "$RUN_LIVE" = 1 ]; then
  for i in $(seq 0 $((SEATS-1))); do
    V=${VAULTS[$i]}
    AB=$(cast call "$V" 'assetBalance()(uint256)' --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
    SB=$(cast call "$V" 'stableBalance()(uint256)' --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
    ARMED=$(cast call "$BRAIN" 'guardClientActiveOf(uint256,address,address)(bool)' 4663 "${FEEDS[$i]}" "$V" --rpc-url "$RPC_MAIN" 2>/dev/null)
    echo "  vault $V: asset=$AB stable=$SB armed=$ARMED"
  done
else
  echo "  [dry] the vault balances and the brain's arming are live-run checks"
fi
echo "== done: $SEATS seats, level $LEVEL, the algorithm's choice, zero operator arithmetic"
