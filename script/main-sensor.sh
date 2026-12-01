#!/usr/bin/env bash
# main-sensor.sh — the mainnet guard-family health check (every 30 min
# via cron). GREEN exit 0 / RED exit 1; report next to the script.
#
# Checks (thresholds = the SCSVS G1.9 refill discipline: warn BEFORE
# the burn cap bites; every number is a measured burn or a wired policy):
#   1. brain reserves (the REACT bank; burn ~2.3/day)      RED < 3
#   2. brain debt > 0 (the vendor canon: silent stop)       RED
#   3. dog reserves (burn ~0.2/day, depot feeds 0.2)        RED < 0.05
#   4. depot balance (12 seeded, burn rate 2.6/day)         RED < 2
#   5. executor ETH tank 4663 (0.0035 seeded, ~60/day)      RED < 0.0005
#   6. executor proxy debt > 0 (delivery pause)             RED
#   7. both client vaults hold assets (the demo position)    RED if empty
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
C1_VAULT=0x692b423db2849dcc4e262a2b1ea714bdb116ce3c
C2_VAULT=0xd7bb05ba54e5e2a284ce1be4055a40a26b5b3c92
DOG=0xF72f7cdAD29fE63c9Bf9E3a753f625958D84a199
FUND=0x0A5d7cd39B23a594f584E2B0D317ac40F6dfb283
TSLA=0x322F0929c4625eD5bAd873c95208D54E1c003b2d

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
dog_res=$(num "$(cast call $OMNI 'reserves(address)(uint256)' $DOG --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')")
dog_debt=$(num "$(cast call $OMNI 'debt(address)(uint256)' $DOG --rpc-url $RPC_MAIN 2>/dev/null | awk '{print $1}')")
depot_bal=$(num "$(cast balance $FUND --rpc-url $RPC_MAIN 2>/dev/null)")
tank=$(num "$(cast balance $EXEC --rpc-url $RPC_RH 2>/dev/null)")
exec_debt=$(num "$(cast call $PROXY 'debt(address)(uint256)' $EXEC --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')")
c1_tsla=$(num "$(cast call $TSLA 'balanceOf(address)(uint256)' $C1_VAULT --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')")
c2_tsla=$(num "$(cast call $TSLA 'balanceOf(address)(uint256)' $C2_VAULT --rpc-url $RPC_RH 2>/dev/null | awk '{print $1}')")

chk "brain reserves (REACT)" "$brain_res" 3
chk "brain debt" "$brain_debt" 0 gt
chk "dog reserves (REACT)" "$dog_res" 0.05
chk "dog debt" "$dog_debt" 0 gt
chk "depot balance (REACT)" "$depot_bal" 2
chk "executor tank (ETH)" "$tank" 0.0005
chk "executor proxy debt (ETH)" "$exec_debt" 0 gt
chk "client1 vault TSLA" "$c1_tsla" 0.001
chk "client2 vault TSLA" "$c2_tsla" 0.001

ST=GREEN; [ "$R" = 1 ] && ST=RED
TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf "%s main-sensor %s\n%s" "$TS" "$ST" "$OUT" | tee sensor-main-report.txt | head -12
exit $R
