#!/usr/bin/env bash
# rh-entry-rank.sh — THE ENTRY RANK (ADR-ENTRY §3/§4): which assets a
# new client's money buys first.
#
# The rule (every input measured, nothing "на глаз"):
#   strength = live price / the fast-window maximum of the asset's
#              OWN tape (the brain's seeded+live history, 1597)
#              — George-Hwang nearness: closer to the high = stronger.
#   primary  : strength (descending).
#   tie band : candidates within 10% of the leader's strength order by
#              accrued dividend yield (desc) — the income-quality tilt.
#   gate     : strict windows — a feed with fewer closed bars than the
#              window is UNRANKABLE (excluded, printed as BOOTSTRAP).
#
# The basket (ADR-ENTRY §5): top-N of the level (L1/L3 → 2, L2 → 3),
# equal split of the capital; each seat's target share is separately
# vol-scaled inside the vault (the factory's targetScaleBps).
#
# Usage:  rh-entry-rank.sh <level 1|2|3> [maxN]
# Env:    MAIN_RULES (the brain, 1597), MAIN_RPC / RH_RPC (defaults
#         public), SPECTRUM_FILE (default: the measured 26.11 json).
#
# READ-ONLY: views on both chains, no state ever changes.
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"

LEVEL=${1:?level 1|2|3}
MAXN=${2:-0}
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
BRAIN=${MAIN_RULES:?set MAIN_RULES (the 1597 brain)}
SPECTRUM_FILE=${SPECTRUM_FILE:-internal/docs/evidence/rh-spectrum-261126.json}

case "$LEVEL" in
  1) FASTDAYS=10; DEFAULTN=2; BAND="low" ;;
  2) FASTDAYS=15; DEFAULTN=3; BAND="medium" ;;
  3) FASTDAYS=20; DEFAULTN=2; BAND="high" ;;
  *) echo "level must be 1|2|3" >&2; exit 1 ;;
esac
[ "$MAXN" = "0" ] && MAXN=$DEFAULTN

# the tie band width (ADR-ENTRY §3, [revisit] — validated on history)
TIEBAND_PCT=10

TMP=$(mktemp)
python3 - "$SPECTRUM_FILE" "$BAND" > "$TMP" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for a in d["assets"]:
    if a.get("recommendedLevel") == sys.argv[2]:
        print(f'{a["ticker"]} {a["token"]} {a["feed"]} {a["volDailyPct"]} {a.get("accruedYieldBps", 0)}')
PY
[ -s "$TMP" ] || { echo "no candidates for level $LEVEL (band $BAND)" >&2; exit 1; }

printf '== ENTRY RANK level %s (fast window %sd, top %d, tie band %s%%) ==\n' "$LEVEL" "$FASTDAYS" "$MAXN" "$TIEBAND_PCT"
printf '%-8s %10s %10s %8s %s\n' TICKER STRENGTH_BPS YIELD_BPS BARS NOTE

ROWS=$(mktemp)
while read -r ticker token feed vol yield; do
  [ -z "$ticker" ] && continue
  bars=$(cast call "$BRAIN" 'tapeBarsOf(uint256,address)(uint256)' 4663 "$feed" --rpc-url "$RPC_MAIN" 2>/dev/null | awk '{print $1}')
  bars=${bars:-0}
  wmax=$(cast call "$BRAIN" 'windowMaxOf(uint256,address,uint256)(uint256)' 4663 "$feed" "$FASTDAYS" --rpc-url "$RPC_MAIN" 2>/dev/null | awk '{print $1}')
  price=$(cast call "$feed" 'latestAnswer()(int256)' --rpc-url "$RPC_RH" 2>/dev/null | awk '{print $1}')
  if [ "${bars:-0}" -lt "$FASTDAYS" ] || [ -z "$wmax" ] || [ "$wmax" = "0" ] || [ -z "$price" ] || [ "$price" -le 0 ]; then
    printf '%-8s %10s %10s %8s %s\n' "$ticker" "-" "-" "$bars" "BOOTSTRAP (tape too short / feed silent)"
    continue
  fi
  strength=$(python3 -c "print(int($price * 10000 // $wmax))")
  printf '%-8s %10s %10s %8s %s\n' "$ticker" "$strength" "$yield" "$bars" "vol ${vol}%/d"
  echo "$strength $yield $ticker" >> "$ROWS"
done < "$TMP"
rm -f "$TMP"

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
