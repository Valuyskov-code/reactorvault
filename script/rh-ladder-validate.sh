#!/usr/bin/env bash
# rh-ladder-validate.sh — THE LADDER VALIDATION (ADR-ENTRY: "numbers
# proven by measurement on history, not because the registry said so").
#
# What it does: replays the guard presets (the ladder + breakout
# re-entry) over ~5 years of REAL daily closes (Yahoo chart API, the
# same papers the spectrum holds) and prints, per (asset, level):
#   - fires per year (trim / exit50 / exit100) — the absurdity gate
#     (a sane ladder fires a handful of times a year, not daily);
#   - the GUARDED max drawdown of the whole capital vs the BUY&HOLD
#     one — the point of the product;
#   - the final value ratio (the honest price of protection);
#   - round count and the average round length.
#
# Model honesty (documented simplifications):
#   - daily closes (the tape's own granularity); intraday extremes
#     would fire earlier — the close-based rungs are CONSERVATIVE;
#   - trades cost the MEASURED v4 pool fee per asset (bps from the
#     26.11 spectrum; slippage on top is not modeled);
#   - the channel exits (N/2N minimum breaks) are NOT modeled here —
#     this validates the LADDER presets; the channel windows were
#     canon-checked in ADR-TREND-CORE;
#   - dividends: the daily closes are price-only; the token's feed is
#     total-return — the validation errs against us, not for us.
#
# READ-ONLY: downloads public daily data, prints a report. Nothing
# touches the repo state.
set -euo pipefail

CACHE=${XDG_CACHE_HOME:-/tmp/opencode}/rh-ladder
mkdir -p "$CACHE"

TICKERS="SPY AAPL TSLA META MSTR MSFT NVDA USO GOOGL"
for t in $TICKERS; do
  if [ ! -s "$CACHE/$t.json" ]; then
    curl -s --max-time 30 "https://query1.finance.yahoo.com/v8/finance/chart/$t?range=5y&interval=1d" \
      -H "User-Agent: Mozilla/5.0" -o "$CACHE/$t.json"
  fi
done

python3 - "$CACHE" <<'PY'
import json, sys, os
from datetime import datetime

cache = sys.argv[1]

# the presets (deploy-guard-main.sh, registry 26.11/02.12): warn/mid/hard in bps,
# target share, the entry window N (ADR-TREND-CORE)
LEVELS = {
    1: {"warn": 500,  "mid": 900,  "hard": 1500, "target": 0.30, "N": 20},
    2: {"warn": 800,  "mid": 1500, "hard": 2500, "target": 0.50, "N": 30},
    3: {"warn": 1800, "mid": 3000, "hard": 4000, "target": 0.75, "N": 55},
}
# the measured v4 pool fee per asset (bps, the 26.11 spectrum)
FEE_BPS = {"SPY": 5, "AAPL": 30, "TSLA": 30, "META": 30, "MSTR": 25, "MSFT": 30, "NVDA": 28, "USO": 12, "GOOGL": 30}

def bars(ticker):
    d = json.load(open(os.path.join(cache, f"{ticker}.json")))
    r = d["chart"]["result"][0]
    ts = r["timestamp"]
    q = r["indicators"]["quote"][0]["close"]
    out = []
    for t, c in zip(ts, q):
        if c is not None:
            out.append((datetime.utcfromtimestamp(t).date(), float(c)))
    return out

def run(px, lvl, fee_bps):
    """One guarded replay. Returns stats. The model: daily closes;
    HWM anchor; deepening rungs fire; full exit -> wait for the N-day
    max breakout to re-enter at the target share."""
    p = LEVELS[lvl]
    warmup = p["N"]
    cash = 100.0
    shares = 0.0
    anchor = 0.0
    rung = 0
    fires = {"trim": 0, "mid": 0, "hard": 0}
    entry_px = None
    rounds = 0
    round_len = []
    cur_len = 0
    peak_total = 100.0
    max_dd = 0.0
    for i in range(warmup, len(px)):
        price = px[i]
        if shares == 0:
            wmax = max(px[i - p["N"]:i])
            if price > wmax:
                buy_usd = cash * p["target"] * (1 - fee_bps / 10_000)
                shares = buy_usd / price
                cash -= cash * p["target"]
                anchor = price
                rung = 0
                rounds += 1
                cur_len = 0
                entry_px = price
            continue
        cur_len += 1
        if price > anchor:
            anchor = price
        total = cash + shares * price
        peak_total = max(peak_total, total)
        dd = (peak_total - total) / peak_total
        max_dd = max(max_dd, dd)
        drawdown = (anchor - price) / anchor
        new_rung = 3 if drawdown * 10_000 >= p["hard"] else (2 if drawdown * 10_000 >= p["mid"] else (1 if drawdown * 10_000 >= p["warn"] else 0))
        if new_rung > rung:
            if new_rung == 1:
                # trim: sell down TO the target share
                total_now = cash + shares * price
                want = total_now * p["target"]
                have = shares * price
                if have > want:
                    sell_usd = (have - want) * (1 - fee_bps / 10_000)
                    cash += sell_usd
                    shares = want / price
                fires["trim"] += 1
            elif new_rung == 2:
                sell_sh = shares / 2
                cash += sell_sh * price * (1 - fee_bps / 10_000)
                shares -= sell_sh
                fires["mid"] += 1
            else:
                cash += shares * price * (1 - fee_bps / 10_000)
                shares = 0.0
                fires["hard"] += 1
                round_len.append(cur_len)
                cur_len = 0
            rung = new_rung
    total = cash + shares * px[-1] if shares else cash
    return fires, max_dd, total, rounds, round_len

print(f"{'asset':<6} {'lvl':<3} {'trim/y':>7} {'mid/y':>6} {'hard/y':>7} {'rounds':>6} {'avglen':>6} {'guard DD':>9} {'B&H DD':>7} {'DD cut':>7} {'5y value':>9} {'B&H val':>8} {'cost':>6}")
results = []
for t in ["SPY", "AAPL", "TSLA", "META", "MSTR", "MSFT", "NVDA", "USO", "GOOGL"]:
    px = [c for _, c in bars(t)]
    if len(px) < 300:
        print(f"{t}: too short ({len(px)})")
        continue
    years = len(px) / 252
    bh_dd = 0.0
    peak = px[0]
    for c in px:
        peak = max(peak, c)
        bh_dd = max(bh_dd, (peak - c) / peak)
    bh_val = 100 * px[-1] / px[0]
    for lvl in (1, 2, 3):
        fires, g_dd, val, rounds, rl = run(px, lvl, FEE_BPS[t])
        avg_len = sum(rl) / len(rl) if rl else 0
        cut = (bh_dd - g_dd) / bh_dd * 100 if bh_dd > 0 else 0
        cost = (1 - val / bh_val) * 100
        print(f"{t:<6} {lvl:<3} {fires['trim']/years:>7.1f} {fires['mid']/years:>6.1f} {fires['hard']/years:>7.1f} {rounds:>6} {avg_len:>6.0f} {g_dd*100:>8.1f}% {bh_dd*100:>6.1f}% {cut:>6.0f}% {val:>9.1f} {bh_val:>8.1f} {cost:>5.0f}%")
        results.append((t, lvl, fires, years, g_dd, bh_dd, val, bh_val))

# the absurdity verdict
print()
bad = [r for r in results if (r[2]["trim"] + r[2]["mid"] + r[2]["hard"]) / r[3] > 26]
if bad:
    print("ABUSRDITY GATE RED: more than ~26 fires/year (every other trading day):")
    for t, l, f, y, *_ in bad:
        print(f"  {t} L{l}: {(f['trim']+f['mid']+f['hard'])/y:.0f} fires/year")
else:
    print("ABUSRDITY GATE GREEN: no preset fires more than ~26 times a year on any asset.")
dd_cut = sum((r[5] - r[4]) for r in results) / len(results)
print(f"average drawdown cut vs buy&hold: {dd_cut*100:.0f} percentage points")
PY
