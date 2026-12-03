#!/usr/bin/env bash
# rh-spectrum-meta.sh — THE MEASURED TILT (ADR-ENTRY §6/§7): pins each
# spectrum asset's two measured fields —
#
#   accruedYieldBps  the actual dividend yield, measured from the
#                    VENDOR's own corporate-actions feed (cash
#                    dividends per share over the observed window,
#                    over the live price; ~30% US withholding is
#                    already inside the on-chain multiplier steps this
#                    feed mirrors). 0 for non-payers.
#   targetScaleBps   the vol-target scale of the level's share:
#                    scale = clamp(median_vol_of_level / asset_vol,
#                    5_000, 15_000) — the CTA canon, the numbers from
#                    the measured 26.11 spectrum.
#
# Output: the setSpectrumMeta lines for deploy-guard-main.sh AND an
# enriched spectrum copy (accruedYieldBps + targetScaleBps fields).
#
# Usage:   rh-spectrum-meta.sh [spectrum.json] [out.json]
# Network: the vendor REST (api.robinhood.com/rhj) + the live chain
#          price reads (prices via the feed registry in the json).
# READ-ONLY: everything here is a measurement, nothing is sent.
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"

SRC=${1:-internal/docs/evidence/rh-spectrum-261126.json}
OUT=${2:-/dev/stdout}
RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
CA_URL="https://api.robinhood.com/rhj/corporate-actions"

CA=$(mktemp)
curl -s --max-time 30 "$CA_URL" -o "$CA"
[ -s "$CA" ] || { echo "corporate-actions feed unreachable" >&2; exit 1; }

python3 - "$SRC" "$CA" "$RPC_RH" "$OUT" <<'PY'
import json, subprocess, sys
from statistics import median
from collections import defaultdict

src, ca_file, rpc, out = sys.argv[1:5]
spec = json.load(open(src))
cas = json.load(open(ca_file)).get("corpActions", [])

# 1) observed cash dividends per token symbol (USD per share)
divs = defaultdict(float)
for c in cas:
    if c.get("type", "").endswith("CASH_DIVIDEND"):
        rate = c.get("details", {}).get("cashDividend", {}).get("rate")
        if rate:
            divs[c.get("tokenSymbol")] += float(rate)

# 2) the live price per ticker (the spectrum's feed, latestAnswer)
def price_of(feed):
    try:
        r = subprocess.run(
            ["cast", "call", feed, "latestAnswer()(int256)", "--rpc-url", rpc],
            capture_output=True, text=True, timeout=20)
        return int(r.stdout.split()[0]) / 1e8 if r.returncode == 0 else None
    except Exception:
        return None

# 3) the vol scale per level band (the median of the level's admitted)
bands = defaultdict(list)
for a in spec["assets"]:
    bands[a.get("recommendedLevel")].append(a["volDailyPct"])
ref = {b: median(v) for b, v in bands.items()}

lines = []
for a in spec["assets"]:
    ticker = a["ticker"]
    p = price_of(a["feed"])
    y_bps = 0
    if p and p > 0 and divs.get(ticker):
        y_bps = int(round(divs[ticker] / p * 10_000))
    scale = int(round(ref[a["recommendedLevel"]] / a["volDailyPct"] * 10_000))
    scale = max(5_000, min(15_000, scale))
    a["accruedYieldBps"] = y_bps
    a["targetScaleBps"] = scale
    lines.append(
        f'sendR "$FACTORY" \'setSpectrumMeta(address,uint16,uint16)\' {a["token"]} {scale} {y_bps}  # {ticker}'
    )
    print(f'{ticker:<6} yield={y_bps} bps  scale={scale}  (vol {a["volDailyPct"]}%/d, div ${divs.get(ticker, 0):.2f}, px {p})', file=sys.stderr)

print("# ---- ADR-ENTRY §6/§7: the measured tilt (setSpectrumMeta) ----", file=sys.stderr)
print("\n".join(lines), file=sys.stderr)
json.dump(spec, open(out, "w"), indent=1)
PY
rm -f "$CA"
