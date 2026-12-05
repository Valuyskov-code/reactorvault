#!/bin/bash
# withdraw-client.sh — THE RETURN BUTTON (the exit mirror of EnterClient).
#
# One run walks the client's whole exit: finds the client's seats (the
# finisher's SeatCompleted events, client-indexed), withdraws every
# vault (withdrawAll - only the owner's key), sells the stock legs
# back to the dollar through the vaults' own adapters, and bridges the
# proceeds home to USDC on Base as a PLAIN Across order (recipient =
# the client's own key, empty message - the class every relayer
# serves, minutes not hours). The fill lands on Base by the relayers;
# this script's job ends with the order in flight.
#
# Proven live 05.12: the manual sequence this automates returned
# $9.79 of a $10 entry (fees: the bridge in, two pool round-trips,
# the withdrawal fees, the bridge out) - txs in the 05.12 journal.
#
# REHEARSAL: without RUN_LIVE=1 the script prints the discovered
# seats, the planned swaps and the bridge order - nothing is signed.
#
# ENV: CLIENT_KEY (the client's private key); RH_RPC, BASE_RPC;
#      FINISHER (default: the live finisher-2), SPOKE, USDG, USDC,
#      DEST_CHAIN (default 8453); ENTRY_TX (the entry tx hash - the
#      seat scan starts at its block; fallback: SEAT_SCAN_FROM block,
#      default: the last 6h); RUN_LIVE=1 to sign.
#
# Gas: NO cap (the OOG lesson). The client needs ETH dust on 4663.
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"
cd "$(dirname "$0")/.."
set -a; source .env 2>/dev/null || true; set +a

RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
RPC_BASE=${BASE_RPC:-https://mainnet.base.org}
FINISHER=${FINISHER:-0x5E6D36aC3Fd4300e371c50867925358e06A77AcC}
SPOKE=${SPOKE:-0xD29C85F15DF544bA632C9E25829fd29d767d7978}
USDG=${USDG:-0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168}
USDC=${USDC:-0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913}
DEST_CHAIN=${DEST_CHAIN:-8453}
MIN_OUT_BPS=${MIN_OUT_BPS:-9900}

[ -n "${CLIENT_KEY:-}" ] || { echo "STOP: CLIENT_KEY is required"; exit 1; }
CLIENT=$(cast wallet address "$CLIENT_KEY")
echo "== [0] client $CLIENT"

# ---- [1] the seat scan window (the K8 canon: chunked, <=1900 blocks)
LATEST=$(cast block-number --rpc-url "$RPC_RH")
if [ -n "${ENTRY_TX:-}" ]; then
  FROM=$(( $(cast receipt "$ENTRY_TX" --rpc-url "$RPC_RH" --json | python3 -c "import json,sys; print(int(json.load(sys.stdin)['blockNumber'],16))") ))
elif [ -n "${SEAT_SCAN_FROM:-}" ]; then
  FROM=$SEAT_SCAN_FROM
else
  FROM=$(( LATEST - 108000 )) # ~6h at the measured RH pace
fi
[ "$FROM" -lt 1 ] && FROM=1
echo "   seat scan: blocks $FROM..$LATEST"

# ---- [2] discover the client's seats (SeatCompleted, client-indexed)
SEATS=$(python3 - "$FROM" "$LATEST" "$CLIENT" <<'PYEOF'
import subprocess, json, sys
frm, to, client = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
rh = subprocess.run(['bash','-c','echo $RH_RPC'],capture_output=True,text=True).stdout.strip() or 'https://rpc.mainnet.chain.robinhood.com'
rh = 'https://rpc.mainnet.chain.robinhood.com'
fin = '0x5E6D36aC3Fd4300e371c50867925358e06A77Acc'
tclient = '0x' + client[2:].lower().rjust(64,'0')
seats = []
cur = frm
while cur <= to:
    hi = min(cur + 1899, to)
    out = subprocess.run(['cast','logs','--address',fin,'--from-block',str(cur),'--to-block',str(hi),
                          'SeatCompleted(address,uint8,address,address,uint256)','--json','--rpc-url',rh],
                         capture_output=True,text=True).stdout
    try: evs = json.loads(out)
    except Exception: evs = []
    if not isinstance(evs, list): evs = []
    for e in evs:
        t = e.get('topics', [])
        if len(t) >= 3 and t[1].lower() == tclient:
            d = e['data'][2:]
            w = [d[i:i+64] for i in range(0, len(d), 64)]
            seats.append({'index': int(t[2],16), 'vault': '0x'+w[0][-40:], 'asset': '0x'+w[1][-40:], 'bought': int(w[2],16)})
    cur = hi + 1
seats.sort(key=lambda s: s['index'])
print(json.dumps(seats))
PYEOF
)
echo "   seats: $SEATS"
N=$(python3 -c "import json; print(len(json.loads('''$SEATS''')))")
[ "$N" -eq 0 ] && echo "== no seats in the window (a plain-order entry has none by design) - proceeding to the dollar bridge"

# ---- [3] per seat: withdrawAll, then sell the stock leg via the vault's adapter
TOTAL_USDG=0
for i in $(seq 0 $((N-1))); do
  VAULT=$(python3 -c "import json; print(json.loads('''$SEATS''')[$i]['vault'])")
  ASSET=$(python3 -c "import json; print(json.loads('''$SEATS''')[$i]['asset'])")
  ADAPTER=$(cast call "$VAULT" 'swapAdapter()' --rpc-url "$RPC_RH" | cut -c27-66)
  BUYUSD=$(cast call "$FINISHER" "seatOf(address,uint8)(address,uint256,uint256,uint256,bool)" "$CLIENT" "$i" --rpc-url "$RPC_RH" | awk 'NR==2 {print $1}')
  echo "== [3.$i] seat $i: vault $VAULT asset $ASSET adapter 0x$ADAPTER"
  if [ "${RUN_LIVE:-0}" = 1 ]; then
    WOUT=$(cast send "$VAULT" 'withdrawAll()' --private-key "$CLIENT_KEY" --rpc-url "$RPC_RH" --json 2>&1 || true)
    WTX=$(echo "$WOUT" | python3 -c "
import json,sys
try:
    r = json.load(sys.stdin)
    ok = str(r.get('status','')) in ('1', '0x1', '1 (success)')
    print(r.get('transactionHash','') if ok else 'REVERT')
except Exception:
    print('REVERT')" 2>/dev/null || echo REVERT)
    if [ "${WTX:-REVERT}" = "REVERT" ]; then
      echo "   seat $i: nothing to withdraw (already returned) - skip"
    else
      echo "   withdrawAll tx ${WTX:0:20}… ok"
    fi
    STOCK=$(cast call "$ASSET" 'balanceOf(address)(uint256)' "$CLIENT" --rpc-url "$RPC_RH" | awk '{print $1}')
    if [ "$STOCK" != "0" ] && [ -n "$STOCK" ]; then
      MINOUT=$(( BUYUSD * MIN_OUT_BPS / 10000 ))
      cast send "$ASSET" 'approve(address,uint256)' "0x$ADAPTER" "$STOCK" --private-key "$CLIENT_KEY" --rpc-url "$RPC_RH" > /dev/null
      cast send "0x$ADAPTER" 'swap(address,address,uint256,uint256)' "$ASSET" "$USDG" "$STOCK" "$MINOUT" \
        --private-key "$CLIENT_KEY" --rpc-url "$RPC_RH" --json \
        | python3 -c "import json,sys; r=json.load(sys.stdin); print('   swap tx', r['transactionHash'][:20]+'…', r['status'])"
    fi
  else
    echo "   [dry] withdrawAll $VAULT; swap $ASSET via 0x$ADAPTER (floor $(( BUYUSD * MIN_OUT_BPS / 10000 )))"
  fi
done

# ---- [3b] sell ANY leftover stock legs the client still holds (decoupled
#      from the withdrawals: a re-run must sweep tokens left by an
#      interrupted earlier run - the button is idempotent)
if [ "${RUN_LIVE:-0}" = 1 ]; then
  python3 -c "import json; assets=sorted(set(s['asset'] for s in json.loads('''$SEATS'''))); print('\n'.join(assets))" | while read -r ASSET; do
    [ -z "$ASSET" ] && continue
    ADAPTER=$(cast call $(python3 -c "
import json
seats = json.loads('''$SEATS''')
for s in seats:
    if s['asset'] == '$ASSET':
        print(s['vault']); break") 'swapAdapter()' --rpc-url "$RPC_RH" | cut -c27-66)
    STOCK=$(cast call "$ASSET" 'balanceOf(address)(uint256)' "$CLIENT" --rpc-url "$RPC_RH" | awk 'NR==1 {print $1}')
    if [ -n "$STOCK" ] && [ "$STOCK" != "0" ]; then
      MINOUT=1000000
      cast send "$ASSET" 'approve(address,uint256)' "0x$ADAPTER" "$STOCK" --private-key "$CLIENT_KEY" --rpc-url "$RPC_RH" > /dev/null
      cast send "0x$ADAPTER" 'swap(address,address,uint256,uint256)' "$ASSET" "$USDG" "$STOCK" "$MINOUT" \
        --private-key "$CLIENT_KEY" --rpc-url "$RPC_RH" --json \
        | python3 -c "import json,sys; r=json.load(sys.stdin); print('   leftover swap tx', r['transactionHash'][:20]+'…', r['status'])"
    fi
  done
fi
USDG_BAL=$(cast call "$USDG" 'balanceOf(address)(uint256)' "$CLIENT" --rpc-url "$RPC_RH" | awk '{print $1}')
echo "== [4] USDG to bridge: $USDG_BAL"
if [ "${RUN_LIVE:-0}" = 1 ] && [ "$USDG_BAL" != "0" ] && [ -n "$USDG_BAL" ]; then
  MINOUT=$(( USDG_BAL * MIN_OUT_BPS / 10000 ))
  cast send "$USDG" 'approve(address,uint256)' "$SPOKE" "$USDG_BAL" --private-key "$CLIENT_KEY" --rpc-url "$RPC_RH" > /dev/null
  cast send "$SPOKE" 'depositV3Now(address,address,address,address,uint256,uint256,uint256,address,uint32,uint32,bytes)' \
    "$CLIENT" "$CLIENT" "$USDG" "$USDC" "$USDG_BAL" "$MINOUT" "$DEST_CHAIN" 0x0000000000000000000000000000000000000000 7200 0 0x \
    --private-key "$CLIENT_KEY" --rpc-url "$RPC_RH" --json \
    | python3 -c "import json,sys; r=json.load(sys.stdin); print('   bridge tx', r['transactionHash'], r['status'])"
  echo "== the return is in flight: USDC lands at $CLIENT on chain $DEST_CHAIN within minutes (a plain fill)."
else
  echo "   [dry] approve $SPOKE; depositV3Now($CLIENT, $CLIENT, USDG->USDC, $USDG_BAL, floor $(( USDG_BAL * MIN_OUT_BPS / 10000 )), $DEST_CHAIN, empty message)"
fi
echo "== done"
