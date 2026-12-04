#!/usr/bin/env bash
# rh-seed-tapes.sh — THE TAPE SEEDER (ADR-ENTRY §2): plants each feed's
# ON-CHAIN round history into the brain as daily bars, so the strict
# windows and the entry rank work from the first minute of family #5.
#
# Source of truth: the feeds' own proxy round records on 4663
# (getRoundData) — the SAME data the live AnswerUpdated events carry;
# folded to daily bars with the SAME semantics as the brain's tape
# (intraday extremes fold into the day's high/low, one bar per UTC
# day, missed days = no bar — the Donchian trading-day semantics).
#
# REHEARSAL FIRST (the W3 canon): without RUN_LIVE=1 the script only
# READS (rounds, bars) and ECHOES the seedTape call. The live run is a
# separate decision.
#
# IDEMPOTENT RE-RUNS: a feed the brain already holds a tape for is
# SKIPPED (tapeBarsOf check — the contract itself refuses a re-seed,
# the skip makes a re-run after a mid-way failure safe); a failed send
# is reported in the SEED FAILURES summary and does not stop the rest.
#
# Usage:   rh-seed-tapes.sh [feedProxy ...]   (default: the 9 spectrum
#          feeds with their measured proxies)
# Env:     RH_RPC (4663, rounds), MAIN_RPC + MAIN_RULES (the brain),
#          DEPLOYER_PRIVATE_KEY (the brain's owner, live runs only).
#
# The proxy round id encodes (phaseId << 64) | n: we walk from
# latestRound DOWN to the window edge, one getRoundData per round.
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"

RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
BRAIN=${ENTRY_BRAIN:-${MAIN_RULES:?set MAIN_RULES or ENTRY_BRAIN (the tape target)}}
LIVE=${RUN_LIVE:-0}
DAYS=${SEED_DAYS:-60}

# the 9 measured feeds (the emitter = the brain's subscription
# target; the PROXY = the round-history source, feedSecondary column
# of the measured 26.11 spectrum)
FEEDS=(
  "SPY    0x319724394D3A0e3669269846abE664Cd621f9f6A 0xa68CA83408bE3f78d1c58a82081c619e9d21486d"
  "AAPL   0x6B22A786bAa607d76728168703a39Ea9C99f2cD0 0x4bDbb3150014c6Ab2C6D9347B0779c49015a2f3f"
  "TSLA   0x39eDf5ef54150A30d2C4F1b982FbB8f93050BC37 0xE7Ea55A0F579a80c7110fb30E949A416Cd7735d2"
  "META   0x7C38C00C30BEe9378381E7B6135d7283356D71b1 0x5cBC53D382E56cBb223f118CF8Eefb6c9c2759f5"
  "MSTR   0x396118bdFB181e6240E74D243F266B061c0edc3D 0x2521a77F42098357e83bDea7fBb2A38745bf9280"
  "MSFT   0x45C3C877C15E6BA2EBB19eA114Ea508d14C1Af2E 0xaD6D88eab22aa4867Efe807a5311Ed64962f740D"
  "NVDA   0x321A36e441DfBadA01Aa6f9884F14a344E133D1F 0xFE941871d8c2AC48C70A62f864De47090Ef8171d"
  "USO    0xa6ac45e27d19f91c55109191d71cfba4a9f5fbe1 0x6D054DECb74Cf8ef3675B0Abc100e02921176EdF"
  "GOOGL  0x53e040D2C8c9278cBc4b702328aC652068a0E063 0xf7FE6f0Af535f2c1c20Ab6cEB1fa46777c2e1B4E"
)
[ $# -gt 0 ] && FEEDS=("$@")

FAILED=""
for row in "${FEEDS[@]}"; do
  read -r ticker emitter proxy <<<"$row"
  echo "== $ticker: walking rounds back $DAYS days =="
  BARS=$(mktemp)
  python3 - "$proxy" "$DAYS" "$RPC_RH" "$BARS" <<'PY'
import json, subprocess, sys, time

proxy, days, rpc, out = sys.argv[1:5]
r = subprocess.run(["cast", "call", proxy, "latestRound()(uint80)", "--rpc-url", rpc],
                   capture_output=True, text=True, timeout=30)
latest = int(r.stdout.split()[0])
edge = time.time() - int(days) * 86400

bars = {}   # day1 -> [high, low]
count = 0
rid = latest
while rid > 0:
    rr = subprocess.run(["cast", "call", proxy,
                         "getRoundData(uint80)(uint80,int256,uint256,uint256,uint80)",
                         str(rid), "--rpc-url", rpc],
                        capture_output=True, text=True, timeout=30)
    if rr.returncode != 0:
        break  # ran past the phase's history
    parts = rr.stdout.replace("[", " ").replace("]", " ").split()
    # cast prints each value as "raw [pretty]" — the raw ones sit at even indices
    answer, updated = int(parts[2]), int(parts[4])
    if answer <= 0 or updated == 0 or updated < edge:
        if updated and updated < edge:
            break
        rid -= 1
        continue
    day1 = updated // 86400 + 1
    b = bars.setdefault(day1, [answer, answer])
    b[0] = max(b[0], answer)
    b[1] = min(b[1], answer)
    count += 1
    rid -= 1
    if rid % 200 == 0:
        print(f"   ...{count} rounds read", file=sys.stderr)

days_sorted = sorted(bars)
words = []
for d in days_sorted:
    hi, lo = bars[d]
    words.append(f"{(d << 192) | (hi << 96) | lo}")
print(f"   rounds={count} days={len(days_sorted)} first={days_sorted[0] if days_sorted else '-'} last={days_sorted[-1] if days_sorted else '-'}", file=sys.stderr)
open(out, "w").write("\n".join(words))
PY
  NBARS=$(wc -l < "$BARS")
  if [ "$NBARS" -lt 10 ]; then
    echo "   only $NBARS bars — skipping (too short to matter)"
    rm -f "$BARS"; continue
  fi
  # script-level idempotence: the brain already holding a tape → skip
  # (the contract refuses a re-seed; the skip makes re-runs safe)
  HELD=$(cast call "$BRAIN" 'tapeBarsOf(uint256,address)(uint256)' 4663 "$emitter" \
    --rpc-url "$RPC_MAIN" 2>/dev/null | awk '{print $1}' || true)
  if [ "${HELD:-0}" -gt 0 ] 2>/dev/null; then
    echo "   SKIP: the brain already holds a ${HELD}-bar tape"
    rm -f "$BARS"; continue
  fi
  # comma-separated, NO trailing separator — cast's array parser takes
  # "[w1,w2,…]" (space-separated or trailing-space arrays fail: the
  # 01.12 quoting lesson's next of kin, live-only — rehearsals echo
  # and never parse)
  ARGS=$(paste -sd, "$BARS")
  if [ "$LIVE" = "1" ]; then
    if cast send "$BRAIN" 'seedTape(uint256,address,uint256[])' 4663 "$emitter" "[$ARGS]" \
      --private-key "$DEPLOYER_PRIVATE_KEY" --rpc-url "$RPC_MAIN" >/dev/null 2>&1; then
      echo "   SEEDED: $NBARS bars (last stays open)"
    else
      echo "   ⚠ $ticker: seed FAILED (send error) — re-run the script; seeded feeds are skipped"
      FAILED="$FAILED $ticker"
    fi
  else
    echo "   REHEARSAL: seedTape(4663, $emitter, [$NBARS words]) — add RUN_LIVE=1 to send"
  fi
  rm -f "$BARS"
done

if [ -n "$FAILED" ]; then
  echo "SEED FAILURES:$FAILED — re-run script/rh-seed-tapes.sh (idempotent)"
  exit 1
fi
