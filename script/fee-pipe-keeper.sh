#!/usr/bin/env bash
# fee-pipe-keeper.sh — THE FEE-PIPE KEEPER (the "fees → fuel" pipe, ADR-GAS
# extension, the 04.12 decision): moves the executor's settled guard fees
# into the auto-faucet buyer's USDC float, and keeps the operator's
# reactive-gas pocket funded from the depot. The on-chain sweep (the
# executor bridging by itself) is the post-submission ADR; until then
# this host keeper is the pipe, per the same cron pattern as the sensors.
#
# Block 1 — THE FEE PIPE (daily economics at demo load):
#   executor USDG balance ≥ SWEEP_THRESHOLD (1e6 = $1) →
#   withdrawGuardFees(USDG → A) → approve → Across depositV3Now
#   (USDG@4663 → USDC@8453, recipient = the RefuelBuyer float).
#   The $1 floor amortizes the bridge (measured 04.12: relay fee
#   ~0.09% on $10; orders below ~$0.1 sit unfilled for hours).
#   minOut = 99% of input (the day's live bridge cost 0.087%; the
#   margin is 10×). fillDeadlineOffset 2h (the day's live pattern).
#
# Block 2 — THE OPERATOR GAS POCKET (the "self-feeding" directive):
#   A@1597 native REACT < FLOOR (3) → depot.withdraw(PORTION=2).
#   Mirrors the depot's own ward canon for the brain (floor 3 /
#   portion 2, G1.9). DAILY_CAP 6 REACT bounds the blast radius.
#   State file /tmp/fee-pipe-keeper.state (date + withdrawn today).
#
# REHEARSAL FIRST (the W3 canon): without RUN_LIVE=1 the script only
# READS balances and ECHOES the planned transactions. The live run is
# a separate decision (cron sets RUN_LIVE=1).
#
# Env:   RH_RPC (4663), MAIN_RPC (1597), BASE_RPC (8453),
#        DEPLOYER_PRIVATE_KEY (the executor owner / depot owner = A;
#        live runs only — the key lives in ~/.secrets, never in the repo).
#
# Known white spots (post-submission work): no live Across quote in
# the loop (a filtering proxy 404s app.across.to; the 99% bound is
# the conservative fallback); unfilled-bridge-order recovery path is
# unverified against the live SpokePool ABI.
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"

RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_BASE=${BASE_RPC:-https://mainnet.base.org}
LIVE=${RUN_LIVE:-0}

EXEC=0x479ea63Ff2DFc4C553611BE0d87445EFf2C62136   # the #5 executor (4663)
USDG=0x5fc5360d0400a0fd4f2af552add042d716f1d168     # the fee stable (4663)
SPOKE=0xD29C85F15DF544bA632C9E25829fd29d767d7978    # Across SpokePool (4663, the day's live route)
USDC_B=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913  # USDC (Base)
BUYER=0xe9393939bCa7d559077c8F8835F600b38e959747   # RefuelBuyer v11 (Base, the float)
FUND=0x54Ba923379c767E197BA05F5c0dd6e1bb34f0e63    # ReliefFund depot (1597)
A=0xF696ae41aAb9A8979F18086d70d5e6A9Bf9FF53a       # the operator

SWEEP_THRESHOLD=1000000   # $1 (6 dec)
MINOUT_BPS=9900           # 99% of input
FILL_DEADLINE=7200        # 2h
GAS_FLOOR=3000000000000000000        # 3 REACT (the ward canon mirror)
GAS_PORTION=2000000000000000000      # 2 REACT per feed
GAS_DAILY_CAP=6000000000000000000    # 6 REACT/day max
STATE=/tmp/fee-pipe-keeper.state

send() { # target, sig, args..., --value optional last
  if [ "$LIVE" = "1" ]; then
    cast send "$@" --private-key "$DEPLOYER_PRIVATE_KEY" 2>&1 | grep -E 'transactionHash|^status' | head -2
  else
    echo "   REHEARSAL: cast send $*"
  fi
}

echo "== fee-pipe-keeper $(date -u +%FT%TZ) (LIVE=$LIVE) =="

# ---- Block 1: the fee pipe -------------------------------------------------
FEES=$(cast call $USDG 'balanceOf(address)(uint256)' $EXEC --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')
FEES=${FEES:-0}
echo "executor fees: $FEES USDG (threshold $SWEEP_THRESHOLD)"
if [ "$FEES" -ge "$SWEEP_THRESHOLD" ]; then
  MINOUT=$(python3 -c "print($FEES * $MINOUT_BPS // 10000)")
  echo "PIPE: sweeping $FEES USDG → USDC@Base (minOut $MINOUT) → buyer float"
  send $EXEC 'withdrawGuardFees(address,address,uint256)' $USDG $A $FEES --rpc-url $RPC_RH
  send $USDG 'approve(address,uint256)' $SPOKE $FEES --rpc-url $RPC_RH
  send $SPOKE 'depositV3Now(address,address,address,address,uint256,uint256,uint256,address,uint32,uint32,bytes)' \
    $A $BUYER $USDG $USDC_B $FEES $MINOUT 8453 0x0000000000000000000000000000000000000000 $FILL_DEADLINE 0 0x --rpc-url $RPC_RH
else
  echo "PIPE: below threshold — nothing to sweep"
fi

# ---- Block 2: the operator gas pocket (1597) --------------------------------
BAL=$(cast balance $A --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')
BAL=${BAL:-0}
TODAY=$(date -u +%F)
WITHDRAWN_TODAY=0
if [ -f "$STATE" ] && [ "$(head -1 "$STATE")" = "$TODAY" ]; then
  WITHDRAWN_TODAY=$(tail -1 "$STATE")
fi
echo "operator pocket: $BAL REACT (floor $GAS_FLOOR, used today $WITHDRAWN_TODAY)"
python3 -c "import sys; sys.exit(0 if $BAL < $GAS_FLOOR and $WITHDRAWN_TODAY < $GAS_DAILY_CAP else 1)" || { echo "POCKET: above floor or cap reached — no feed"; exit 0; }
FED=$(python3 -c "print(min($GAS_PORTION, $GAS_DAILY_CAP - $WITHDRAWN_TODAY))")
echo "POCKET: feeding $FED REACT from the depot"
send $FUND 'withdraw(address,uint256)' $A $FED --rpc-url $RPC_MAIN
if [ "$LIVE" = "1" ]; then # the state counter only moves on real feeds
  NEW_TOTAL=$(python3 -c "print($WITHDRAWN_TODAY + $FED)")
  printf '%s\n%s\n' "$TODAY" "$NEW_TOTAL" > "$STATE"
fi
