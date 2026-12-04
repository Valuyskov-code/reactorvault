#!/usr/bin/env bash
# main-sensor.sh — the mainnet guard-family #5 health check (every 30
# min via cron). GREEN exit 0 / RED exit 1; report next to the script.
#
# Checks (thresholds = the SCSVS G1.9 refill discipline: warn BEFORE
# the burn cap bites; every number is a measured burn or a wired policy):
#   1. brain reserves (the REACT bank; #5 burn estimate 2-3/day) RED < 3
#   2. brain debt > 0 (the vendor canon: silent stop)             RED
#   3. executor ETH tank 4663 (0.0035 seeded, ~60/day)            RED < 0.0005
#   4. executor proxy debt > 0 (delivery pause)                   RED
#   5. the demo basket vaults hold assets (after the capital circle)
#   6. the tapes' latest bar is fresh (the seeding + live folding)
#   7. the keep-alive pair (#5, 03.12): dog reserves/debt, depot
#      balance/horizon, the depot fed count (the patrol heartbeat)
#
# The #4-era dog/depot checks are retired with family #4 (decommissioned
# 03.12: unsubscriptions; the depot was recovered to the deployer; the
# #4 dog paused 03.12 evening — reverts stopped).
set -uo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"
cd "$(dirname "$0")/.."
set -a; source .env; set +a
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
OMNI=0x8888888888888888888888888888888888888888
PROXY=${MAIN_PROXY:-0x476F44b11F5C942c58f4c8E3d0300E5710743585}
BRAIN=${MAIN_RULES:?MAIN_RULES}
EXEC=${MAIN_EXECUTOR:?MAIN_EXECUTOR}
FACTORY=${MAIN_FACTORY:?MAIN_FACTORY}
ENTRY=${MAIN_ENTRY:-}
DOG=${MAIN_DOG:-}
FUND=${MAIN_FUND:-}
FIN=${MAIN_FINISHER:-}
# the demo baskets: the 04.12 re-entry seats (the completion-lane v2 circle;
# the 03.12 seats were withdrawn 04.12 morning — the exit proof)
USDG=0x5fc5360d0400a0fd4f2af552add042d716f1d168
C1_VAULT=0x39c25b7a52a6582a62e458a1f70135413dc6274c
C1_VAULT2=0x78d0b1e710a9a0058dae46072e0a97e0ce2335d5
C2_VAULT=0x3dd207debbca0d327ad4392435dfb863f49f37fd
C2_VAULT2=0xdace659a45a7d2d29153d4aaeb78c6b407c53354
AAPL=0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9
SPY=0x117cc2133c37B721F49dE2A7a74833232B3B4C0C
TSLA=0x322F0929c4625eD5bAd873c95208D54E1c003b2d
TSLA_FEED=0x39eDf5ef54150A30d2C4F1b982FbB8f93050BC37

R=0; OUT=""
chk() { # name value threshold(red-if) [cmp: lt|gt]
  local name=$1 val=$2 thr=$3 cmp=${4:-lt}
  local bad=0
  if [ "$cmp" = lt ]; then bad=$(python3 -c "print(1 if $val < $thr else 0)" 2>/dev/null || echo 1)
  else bad=$(python3 -c "print(1 if $val > $thr else 0)" 2>/dev/null || echo 1); fi
  [ "$bad" = 1 ] && { R=1; OUT+="$name = $val (RED, $cmp $thr)\n"; } || OUT+="$name = $val (ok)\n"
}
num() { python3 -c "print(int('$1')/1e18)" 2>/dev/null || echo -1; }

brain_res=$(num "$(cast call $OMNI 'reserves(address)(uint256)' $BRAIN --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')")
brain_debt=$(num "$(cast call $OMNI 'debt(address)(uint256)' $BRAIN --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')")
tank=$(num "$(cast balance $EXEC --rpc-url $RPC_RH 2>/dev/null)")
exec_debt=$(num "$(cast call $PROXY 'debt(address)(uint256)' $EXEC --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')")
c1_aapl=$(num "$(cast call $AAPL 'balanceOf(address)(uint256)' $C1_VAULT --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')")
# the SPY seats were closed by the clients' $1 demo withdrawals (04.12
# evening: the exit-always-works proof, stable returned); they are
# stable-only seats now - the metric follows the seat's nature
c1_spy=$(python3 -c "print(int('$(cast call $USDG 'balanceOf(address)(uint256)' $C1_VAULT2 --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')')/1e6)")
tape_bars=$(cast call $BRAIN 'tapeBarsOf(uint256,address)(uint256)' 4663 $TSLA_FEED --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')
tape_bars=${tape_bars:-0}
subs_ok=$(cast call $BRAIN 'guardFactories(uint256)(address)' 4663 --rpc-url $RPC_MAIN 2>/dev/null | tr -d '[:space:]')
[ "$subs_ok" = "$FACTORY" ] || { R=1; OUT+="brain factory channel = $subs_ok (RED, expected $FACTORY)\n"; }

chk "brain reserves (REACT)" "$brain_res" 3
chk "brain debt" "$brain_debt" 0 gt
chk "executor tank (ETH)" "$tank" 0.0005
chk "executor proxy debt (ETH)" "$exec_debt" 0 gt
chk "client1 AAPL seat" "$c1_aapl" 0.0001
chk "client1 stable seat" "$c1_spy" 3.0
chk "brain TSLA tape bars" "$tape_bars" 1

# --- the entry lane (03.12): the finisher's window + client-2's seats ---
c2_aapl=$(num "$(cast call $AAPL 'balanceOf(address)(uint256)' $C2_VAULT --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')")
c2_spy=$(python3 -c "print(int('$(cast call $USDG 'balanceOf(address)(uint256)' $C2_VAULT2 --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')')/1e6)")
chk "client2 AAPL seat" "$c2_aapl" 0.0001
chk "client2 stable seat" "$c2_spy" 3.0
if [ -n "$FIN" ]; then
  fin_tank=$(num "$(cast balance $FIN --rpc-url $RPC_RH 2>/dev/null)")
  chk "finisher tank (ETH)" "$fin_tank" 0.00005
fi

# --- the keep-alive pair (#5): dog + depot ---
if [ -n "$DOG" ] && [ -n "$FUND" ]; then
  dog_res=$(num "$(cast call $OMNI 'reserves(address)(uint256)' $DOG --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')")
  dog_debt=$(num "$(cast call $OMNI 'debts(address)(uint256)' $DOG --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')")
  depot_bal=$(num "$(cast balance $FUND --rpc-url $RPC_MAIN 2>/dev/null)")
  horizon=$(cast call $FUND 'horizonLevel()(uint8)' --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')
  horizon=${horizon:-9}
  fed=$(cast call $FUND 'fedCount()(uint256)' --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')
  OUT+="keep-alive: depot=$depot_bal REACT, horizonLevel=$horizon (0=inf,3=~7d,4=<3d), depot fedCount=${fed:-?}\n"
  chk "dog reserves (REACT)" "$dog_res" 0.08
  chk "dog debt" "$dog_debt" 0 gt
  chk "depot balance (REACT)" "$depot_bal" 1
  [ "$horizon" -ge 4 ] 2>/dev/null && { R=1; OUT+="depot horizon level = $horizon (RED, <3 days)\n"; }
fi

ST=GREEN; [ "$R" = 1 ] && ST=RED
TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf "%s main-sensor %s\n%s" "$TS" "$ST" "$OUT" | tee sensor-main-report.txt | head -12
exit $R
