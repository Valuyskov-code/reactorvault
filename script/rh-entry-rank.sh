#!/usr/bin/env bash
# rh-entry-rank.sh — THE ENTRY RANK (ADR-ENTRY §3/§4): which assets a
# new client's money buys first.
#
# EVERYTHING comes off the chain (03.12, the "real solution" commit):
# the door is the admission registry — spectrumList/spectrumCount is
# enumerable, spectrumOf carries the band, the vol scale and the
# accrued yield; the brain holds the tapes; the feeds hold the live
# price. No local data files in the loop: the operator cannot steer
# the choice by feeding a file — the selection is a pure chain read.
#
# The rule (inputs on-chain, parameters = ADR constants):
#   strength = live price / the fast-window maximum of the asset's
#              OWN tape (the brain's seeded+live history, 1597)
#              — George-Hwang nearness: closer to the high = stronger.
#   primary  : strength (descending).
#   tie band : candidates within 10% of the leader's strength order by
#              accrued dividend yield (desc, read off the door) — the
#              income-quality tilt.
#   gate     : strict windows — a feed with fewer closed bars than the
#              window is UNRANKABLE (excluded, printed as BOOTSTRAP).
#
# The basket (ADR-ENTRY §5): top-N of the level (L1/L3 -> 2, L2 -> 3),
# equal split; each seat's target share is vol-scaled inside the vault
# (the door's targetScaleBps).
#
# Usage:  rh-entry-rank.sh <level 1|2|3> [maxN]
# Env:    MAIN_RULES (the brain, 1597), MAIN_FACTORY (the door, 4663),
#         MAIN_RPC / RH_RPC (defaults public).
#
# READ-ONLY: views on both chains, no state ever changes.
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"

LEVEL=${1:?level 1|2|3}
MAXN=${2:-0}
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
BRAIN=${MAIN_RULES:?set MAIN_RULES (the 1597 brain)}
FACTORY=${MAIN_FACTORY:?set MAIN_FACTORY (the 4663 door)}

case "$LEVEL" in
  1) FASTDAYS=10; DEFAULTN=2 ;; # ADR-ENTRY §3: the fast window per level
  2) FASTDAYS=15; DEFAULTN=3 ;;
  3) FASTDAYS=20; DEFAULTN=2 ;;
  *) echo "level must be 1|2|3" >&2; exit 1 ;;
esac
[ "$MAXN" = "0" ] && MAXN=$DEFAULTN

# the tie band width (ADR-ENTRY §3, [revisit] — validated on history)
TIEBAND_PCT=10

ROWS=$(mktemp)
COUNT=$(cast call "$FACTORY" 'spectrumCount()(uint256)' --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}' || true)
[ -n "$COUNT" ] || { echo "the door at $FACTORY does not answer spectrumCount (wrong address / old code?)" >&2; exit 1; }
printf '== ENTRY RANK level %s (fast window %sd, top %d, tie band %s%%; the door enumerated: %s assets) ==\n' \
  "$LEVEL" "$FASTDAYS" "$MAXN" "$TIEBAND_PCT" "$COUNT"
printf '%-8s %10s %10s %8s %s\n' TICKER STRENGTH_BPS YIELD_BPS BARS NOTE

for i in $(seq 0 $((COUNT-1))); do
  ASSET=$(cast call "$FACTORY" 'spectrumList(uint256)(address)' "$i" --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
  # cast decorates round values with a pretty "[1e4]" tail — strip it
  LINE=$(cast call "$FACTORY" 'spectrumOf(address)(bool,address,uint24,int24,uint8,uint16,uint16)' "$ASSET" --rpc-url "$RPC_RH" 2>/dev/null | tr '\n' ' ' | sed 's/\[[^]]*\]//g')
  ACTIVE=$(echo "$LINE" | awk '{print $1}')
  FEED=$(echo "$LINE" | awk '{print $2}')
  BAND=$(echo "$LINE" | awk '{print $5}')
  SCALE=$(echo "$LINE" | awk '{print $6}')
  YIELD=$(echo "$LINE" | awk '{print $7}')
  [ "$ACTIVE" = "true" ] || continue
  [ "$BAND" = "$LEVEL" ] || continue
  TICKER=$(cast call "$ASSET" 'symbol()(string)' --rpc-url "$RPC_RH" 2>/dev/null | tr -d '"' | awk '{print $1}')
  bars=$(cast call "$BRAIN" 'tapeBarsOf(uint256,address)(uint256)' 4663 "$FEED" --rpc-url "$RPC_MAIN" 2>/dev/null | awk '{print $1}')
  bars=${bars:-0}
  wmax=$(cast call "$BRAIN" 'windowMaxOf(uint256,address,uint256)(uint256)' 4663 "$FEED" "$FASTDAYS" --rpc-url "$RPC_MAIN" 2>/dev/null | awk '{print $1}')
  price=$(cast call "$FEED" 'latestAnswer()(int256)' --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
  if [ "${bars:-0}" -lt "$FASTDAYS" ] || [ -z "$wmax" ] || [ "$wmax" = "0" ] || [ -z "$price" ] || [ "$price" -le 0 ]; then
    printf '%-8s %10s %10s %8s %s\n' "$TICKER" "-" "-" "$bars" "BOOTSTRAP (tape too short / feed silent)"
    continue
  fi
  strength=$(python3 -c "print(int($price * 10000 // $wmax))")
  printf '%-8s %10s %10s %8s %s\n' "$TICKER" "$strength" "$YIELD" "$bars" "scale $SCALE (the door's)"
  echo "$strength $YIELD $TICKER" >> "$ROWS"
done

echo
echo "== TOP $MAXN (strength desc; the tie band reorders by yield) =="
python3 - "$ROWS" "$TIEBAND_PCT" "$MAXN" <<'PY'
import sys
rows = [l.split() for l in open(sys.argv[1]).read().splitlines() if l.strip()]
rows = [(int(r[0]), int(r[1]), r[2]) for r in rows]
rows.sort(key=lambda r: -r[0])
tie, maxn = float(sys.argv[2]), int(sys.argv[3])
if rows:
    leader = rows[0][0]
    inband = [r for r in rows if (leader - r[0]) * 100 <= leader * tie]
    rest = [r for r in rows if r not in inband]
    # the tie band orders by accrued yield (desc), then strength
    inband.sort(key=lambda r: (-r[1], -r[0]))
    picked = (inband + rest)[:maxn]
    for i, (s, y, t) in enumerate(picked, 1):
        note = "tie-band: yield decides" if (s, y, t) in inband else ""
        print(f"{i}. {t:<8} strength={s} bps  yield={y} bps  {note}")
else:
    print("(no rankable candidates — seed the tapes first)")
PY
rm -f "$ROWS"
