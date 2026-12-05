#!/usr/bin/env bash
# tick-watcher.sh — THE NIGHT WATCH (04.12 evening, the 05.12 deadline):
# polls brain #7's feed timestamps until the first live tick lands (the
# 24/5 vendor cadence: Friday night ticks are possible, Sat/Sun are not),
# then records the evidence trail — the origin event (4663 logs), the
# brain's react tx (1597), the GuardFired/GuardActed/swap on the executor
# side — into the night-watch log ($NIGHT_WATCH_LOG, default
# /tmp/reactorvault-night-watch.log). Evidence, not action:
set -uo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"

M=https://mainnet-rpc.rnk.dev
RH=https://rpc.mainnet.chain.robinhood.com
B7=0x10f569bb7091976b565D5688Bc4ea9EA849111d8
EXEC=0x479ea63Ff2DFc4C553611BE0d87445EFf2C62136
A_E=0xbb11a21267cfdb63d4935d99a499133dd1744acb
S_E=0x78bcb218fa04b9b3a278ebc865ed320bf8defbac
LOG=${NIGHT_WATCH_LOG:-/tmp/reactorvault-night-watch.log}

log() { echo "$(date -u +%FT%TZ) $*" >> "$LOG"; }

log "night watch started: brain #7, AAPL/SPY on real emitters, seats armed, test boundary c2 SPY mid=741.65"
while true; do
  LA=$(cast call $B7 'guardLastUpdateOf(uint256,address)' 4663 $A_E --rpc-url $M 2>/dev/null | tr -d '0x[:space:]')
  LS=$(cast call $B7 'guardLastUpdateOf(uint256,address)' 4663 $S_E --rpc-url $M 2>/dev/null | tr -d '0x[:space:]')
  if [ -n "$LA" ] || [ -n "$LS" ]; then
    log "!!! TICK DELIVERED: AAPL-lastUpdate=$(cast call $B7 'guardLastUpdateOf(uint256,address)' 4663 $A_E --rpc-url $M 2>/dev/null | awk '{print $1}') SPY-lastUpdate=$(cast call $B7 'guardLastUpdateOf(uint256,address)' 4663 $S_E --rpc-url $M 2>/dev/null | awk '{print $1}')"
    # evidence sweep: last 40 min of AAPL/SPY origin events + the guard events both sides
    BN=$(cast block-number --rpc-url $RH)
    FROM=$((BN-26000))
    cast logs --from-block $FROM --to-block $BN --address $A_E --rpc-url $RH 'AnswerUpdated(int256,uint256,uint256)' --json >> "$LOG" 2>/dev/null
    cast logs --from-block $FROM --to-block $BN --address $S_E --rpc-url $RH 'AnswerUpdated(int256,uint256,uint256)' --json >> "$LOG" 2>/dev/null
    BN7=$(cast block-number --rpc-url $M)
    FROM7=$((BN7-6000))
    E=$(cast logs --from-block $FROM7 --to-block $BN7 --address $B7 --rpc-url $M 'GuardFired(uint8,address,uint256,uint256,uint8)' --json 2>/dev/null)
    [ -n "$(echo "$E" | tr -d '[:space:][]')" ] && log "brain GuardFired: $E"
    E=$(cast logs --from-block $FROM --to-block $BN --address $EXEC --rpc-url $RH 'GuardActed(uint8,address,uint256,uint256,uint256)' --json 2>/dev/null)
    [ -n "$(echo "$E" | tr -d '[:space:][]')" ] && log "executor GuardActed: $E"
    E=$(cast logs --from-block $FROM --to-block $BN --address $EXEC --rpc-url $RH 'GuardSkipped(uint8,address,address,uint8)' --json 2>/dev/null)
    [ -n "$(echo "$E" | tr -d '[:space:][]')" ] && log "executor GuardSkipped: $E"
    log "evidence sweep done; the watcher keeps polling for the guard fire (cooldown 1h, rung deepening)"
  fi
  sleep 240
done
