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
c1_aapl_tok=$(cast call $AAPL 'balanceOf(address)(uint256)' $C1_VAULT --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')
c1_spy_tok=$(cast call $SPY 'balanceOf(address)(uint256)' $C1_VAULT2 --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')
# The seat-value metric (the 05.12 recalibration): a seat is a two-sided
# basket (the risky token half + the stable half), so the health question
# is "is the client's TOTAL money in the seat >= $3.00" — not "is the
# stable half alone >= 3", a yardstick from the pre-split all-stable
# era. The $3.00 floor is derived, not eyeballed: per-seat capital
# $3.95 (the measured 04.12 entry) minus ~6 months of the only honest
# consumers (the duty tariff $0.15/seat/mo + cents of action fees)
# ≈ $3.00. A guard sale moves value BETWEEN the halves (no false
# alarm); a real leak (depeg, theft, a capital-burning bug) trips it.
# Prices come from the same feeds the guard listens to (view calls;
# frozen over a weekend — acceptable for a health check; freshness is
# the brain's own on-chain staleness patrol, a separate layer).
AAPL_PX=$(cast call 0xbb11a21267cfdb63d4935d99a499133dd1744acb 'latestAnswer()(int256)' --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')
SPY_PX=$(cast call 0x78bcb218fa04b9b3a278ebc865ed320bf8defbac 'latestAnswer()(int256)' --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')
AAPL_PX=${AAPL_PX:-0}; SPY_PX=${SPY_PX:-0}
seat_usd() { # vault, token, raw-8dec price -> total seat value in USD
  local v=$1 t=$2 px=$3
  local tok st
  tok=$(cast call $t 'balanceOf(address)(uint256)' $v --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}'); tok=${tok:-0}
  st=$(cast call $USDG 'balanceOf(address)(uint256)' $v --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}'); st=${st:-0}
  python3 -c "print((int('$st')/1e6)+(int('$tok')/1e18)*(int('$px')/1e8))" 2>/dev/null || echo -1
}
c1_aapl=$(seat_usd $C1_VAULT $AAPL $AAPL_PX)
c1_spy=$(seat_usd $C1_VAULT2 $SPY $SPY_PX)
tape_bars=$(cast call $BRAIN 'tapeBarsOf(uint256,address)(uint256)' 4663 $TSLA_FEED --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')
tape_bars=${tape_bars:-0}
subs_ok=$(cast call $BRAIN 'guardFactories(uint256)(address)' 4663 --rpc-url $RPC_MAIN 2>/dev/null | tr -d '[:space:]')
[ "$subs_ok" = "$FACTORY" ] || { R=1; OUT+="brain factory channel = $subs_ok (RED, expected $FACTORY)\n"; }

chk "brain reserves (REACT)" "$brain_res" 3
chk "brain debt" "$brain_debt" 0 gt
chk "executor tank (ETH)" "$tank" 0.0005
chk "executor proxy debt (ETH)" "$exec_debt" 0 gt
chk "client1 AAPL seat (USD total)" "$c1_aapl" 3.0
chk "client1 SPY seat (USD total)" "$c1_spy" 3.0
chk "brain TSLA tape bars" "$tape_bars" 1

# --- the entry lane (03.12): the finisher's window + client-2's seats ---
c2_aapl=$(seat_usd $C2_VAULT $AAPL $AAPL_PX)
c2_spy=$(seat_usd $C2_VAULT2 $SPY $SPY_PX)
chk "client2 AAPL seat (USD total)" "$c2_aapl" 3.0
chk "client2 SPY seat (USD total)" "$c2_spy" 3.0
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
