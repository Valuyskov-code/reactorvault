#!/usr/bin/env bash
# deploy-guard-main.sh — MAIN: the Robinhood risk guardian family
# (ADR-GUARD-RULES §8–9; the "main" generation of deployments.json).
#
# The family:
#   Reactive 1597:  the BRAIN (RulesEngine) — the cron patrol + the
#                   feed ladders + the factory channel.
#   Robinhood 4663: AssetVault, GasVault (the chassis pair the
#                   Executor constructor requires; the margin sweep
#                   needs a real fund or ETH would burn), the
#                   EXECUTOR (guardAction), the FACTORY (the door:
#                   vaultKnown registry, spectrum, risk presets).
#   Base 8453:      ENTRYBASE — the one-signature entry lane: the
#                   USDC permit pull → the fee → the TYPED on-chain
#                   deposit with the Across Spoke Pool
#                   (depositV3Now: who, to whom — the signer only —,
#                   what, which floor, which chain, until when; the
#                   whole order is public calldata, the spoke's
#                   audited escrow holds it while fillers race ~1s).
#
# The dependency circle: the executor's immutable callback sender is
# the BRAIN's address — so the brain's 1597 address is PRECOMPUTED
# (nonce N), the 4663 family deploys first referencing it, and the
# brain deploys LAST at exactly nonce N (mustBe check; NO other 1597
# transaction may leave the deployer wallet between [1] and [3] —
# the wallet receives REACT/ETH fine, SENDING from it moves N).
#
# The brain init subscribes the 1597 CRON emitter (Cron1000, ~13 min
# ticks, measured 26.11: 0.784 s blocks) and the rule is set INACTIVE
# immediately after: ticks run the staleness patrol, never order
# callbacks (ADR-GUARD-RULES §9 — the patrol must not sleep on main;
# an ACTIVE rule would rebalance 110×/day). setGuardFactory then
# subscribes the factory's GuardSafeCreated channel on 4663 — the
# reactive self-onboarding.
#
# The door IS the registry (ADR §8): ONE setGuardFactory line wires
# the executor's admission; no registration calls anywhere.
#
# REHEARSAL FIRST (the W3 canon): without RUN_LIVE=1 the script only
# READS (nonces, balances, precomputes, live cron and proxy checks)
# and echoes every state-changing command. The live run is a separate
# decision — the premortem gate first (evidence/main-deploy-premortem).
#
# RESTART PROCEDURE (a half-finished live run):
#   A failed/aborted run leaves its 4663 contracts as garbage — fine
#   (cents at 0.02 gwei): re-run the script; it recomputes everything.
#   If the brain deploy [3] itself happened, the 1597 nonce burned:
#   the precompute [1] recomputes N (simply re-run — cast nonce is
#   live) and the new executor pair references the NEW brain address.
#   mustBe STOPS the run on any mismatch — never force past it.
#
# Gas: NO cap on forge create (the OOG lesson — a cap burns the nonce
# and buries the precompute). Plain constructor args, no tuples.
# Positive checks after each stage are GETTERS, not deploy strings.
#
# Numbers (every one sourced):
#   feePerAction 500_000 (0.5 USDG)      — GuardIntegration calibration
#                                         (the owner's gate decision:
#                                         the service price)
#   tank seed 0.005 ETH / target 0.001   — the strategy note 25.11 "tank ~$2"
#   staleness 900 s                      — ADR-GUARD-RULES default
#   presets 5/9/15-30, 8/15/25-50,       — the decision register 26.11
#            18/30/40-75, band ±10%,       (vol bands of the spectrum: low ≤2.5%/d,
#            cooldown 1 h, maxStale 900    med ≤4, high >4)
#   duty tariff $0.15/mo (150000)         — ADR-DUTY: actual burn x1.10
#                                         (verified via the vendor MCP
#                                         before the #5 deploy)
#   gapMonths 4.8/6.3/11.3 (x10: 48/63/113) — ADR-DUTY, registry 01.12
#   pocket = tariff x G + $0.5             — the factory computes at the door
#   spectrum 9 assets                    — evidence/rh-spectrum-261126.json
#                                         (measured 26.11)
#   proxy 4663 0x476F…3585                — Reactive-Network
#                                         system-smart-contracts PR #16
#                                         (eth_getCode live 26.11)
#   cron emitter 0x000…fffFfF, Cron1000   — live getLogs 26.11
#   MAIN_REACT_BANK (no default)          — the premortem number: Σ
#                                         (cadence × per-react) ×
#                                         margin 3–5, measured via
#                                         the vendor MCP (cost) BEFORE
#                                         the gate. The deposit IS the
#                                         burn cap (no funds = silent
#                                         stop, the vendor canon).
#   spectrum meta (targetScaleBps/        — rh-spectrum-meta.sh, the
#   accruedYieldBps, 9 lines below)         LIVE 03.12 run (same bands
#                                         as 02.12: scales 7900–15000,
#                                         yields AAPL 8/MSFT 21/NVDA
#                                         17/GOOGL 8 bps)
#   Base spoke 0x09aea4b…EC64             — the live Across quote
#                                         target 03.12; BaseScan
#                                         label "Across Protocol:
#                                         Base Spoke Pool Proxy"
#                                         (verified, $40B+ protocol)
#   entry fee 0 (flat, registry     — ADR-GAS §5: fixes only, zero
#   lever: ≤$1 and ≤2% in code)       percent of the contribution; the
#                                        one-line lever capped in code)
#   fill deadline offset 7200 s           — the live quote 03.12
#                                         (fillDeadline − quoteTs)
#   minOut floor 99% of the net           — the measured route cost
#                                         0.12% on $10 (live quote
#                                         03.12) ×8 headroom
#   seeding ~500 rounds/feed              — measured 02.12 (TSLA:
#                                         502 rounds → 28 bars, ~3 min)
#
# Environment: DEPLOYER_PRIVATE_KEY (live; the W2.2 deployer wallet —
# fresh nonces on both chains), .env (RH_RPC), BASE_RPC (optional
# override), MAIN_REACT_BANK, MAIN_TANK_SEED/TARGET and
# MAIN_ENTRY_FEE (optional overrides).
set -euo pipefail
export PATH="$PATH:${HOME:-/root}/.foundry/bin"
cd "$(dirname "$0")/.."

set -a; source .env; set +a
RPC_MAIN=${MAIN_RPC:-https://mainnet-rpc.rnk.dev}
RPC_RH=${RH_RPC:-https://rpc.mainnet.chain.robinhood.com}
RPC_BASE=${BASE_RPC:-https://mainnet.base.org}
RUN_LIVE=${RUN_LIVE:-0}

# ---- Reactive mainnet (1597) ----
OMNI=0x8888888888888888888888888888888888888888
CRON_EMITTER=0x0000000000000000000000000000000000fffFfF
CRON_SIG="Cron1000(uint256)"
CRON_TOPIC=$(cast keccak "$CRON_SIG") # 0xe20b3129… (live-matched 26.11)

# ---- Robinhood Chain (4663), all measured/verified live ----
PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585 # Reactive callback proxy (PR #16)
PM=0x8366a39cc670b4001a1121b8f6a443a643e40951    # Uniswap v4 PoolManager
QUOTER=0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94 # v4 Quoter
USDG=0x5fc5360d0400a0fd4f2af552add042d716f1d168

# ---- Base (8453), the entry lane ----
USDC_BASE=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913 # native USDC
SPOKE_BASE=0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64 # the Across Spoke Pool (the live quote target 03.12)
ENTRY_FEE=${MAIN_ENTRY_FEE:-0}                      # 0 = the free door (the registry default; flat lever: ≤$1, ≤2% in code)

# ---- calibration ----
FEE_PER_ACTION=${MAIN_FEE_PER_ACTION:-500000}     # 0.5 USDG per served action
TANK_SEED=${MAIN_TANK_SEED:-0.005ether}
TANK_TARGET=${MAIN_TANK_TARGET:-0.001ether}
STALENESS=900
COOLDOWN=3600

# ---- the measured spectrum (rh-spectrum-261126.json, 9 admitted) ----
# "token feed fee tickSpacing band" per line; feeds = the Chainlink
# emitters; the band = the admission level (1/2/3 = low/medium/high
# vol) — the door refuses a mismatched level seat (the on-chain
# "client picks the level, the algorithm picks the asset" rule)
SPECTRUM="
0x117cc2133c37B721F49dE2A7a74833232B3B4C0C 0x319724394D3A0e3669269846abE664Cd621f9f6A 500 5 1    # SPY
0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9 0x6B22A786bAa607d76728168703a39Ea9C99f2cD0 3000 60 1 # AAPL
0x322F0929c4625eD5bAd873c95208D54E1c003b2d 0x39eDf5ef54150A30d2C4F1b982FbB8f93050BC37 3000 60 2 # TSLA
0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35 0x7C38C00C30BEe9378381E7B6135d7283356D71b1 3000 60 2 # META
0xec262a75e413fAfD0dF80480274532C79D42da09 0x396118bdFB181e6240E74D243F266B061c0edc3D 2500 25 3 # MSTR
0xe93237C50D904957Cf27E7B1133b510C669c2e74 0x45C3C877C15E6BA2EBB19eA114Ea508d14C1Af2E 3000 60 2 # MSFT
0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC 0x321A36e441DfBadA01Aa6f9884F14a344E133D1F 2800 28 3 # NVDA
0xa30FA36Db767ad9eD3f7a60fC79526fB4d56D344 0x75a9c76Ef439e2C7c2E5a34Ab105EcFe3766431c 1200 15 2 # USO
0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3 0x53e040D2C8c9278cBc4b702328aC652068a0E063 3000 60 2 # GOOGL
"

# ---- the three risk presets (level warn mid hard target band cooldown maxStale) ----
# levels: 1 low (vol ≤2.5%/day), 2 medium (≤4%), 3 high (>4%) — the spectrum's bands
DUTY_TARIFF=${MAIN_DUTY_TARIFF:-150000}     # $0.15/month (ADR-DUTY: actual burn x1.10, MCP-gated before the #5 deploy)
GAP_1=48                                       # 4.8 dry months x10 (ADR-DUTY, registry 01.12)
GAP_2=63                                       # 6.3
GAP_3=113                                      # 11.3
PRESET_1="1 500 900 1500 3000 1000 $COOLDOWN $STALENESS $GAP_1"
PRESET_2="2 800 1500 2500 5000 1000 $COOLDOWN $STALENESS $GAP_2"
PRESET_3="3 1800 3000 4000 7500 1000 $COOLDOWN $STALENESS $GAP_3"

if [ "$RUN_LIVE" = "1" ]; then
  echo "== LIVE RUN (main: 1597 + 4663) =="
else
  echo "== REHEARSAL (RUN_LIVE unset): reads execute, sends are ECHOED =="
fi
PK=${DEPLOYER_PRIVATE_KEY:?set DEPLOYER_PRIVATE_KEY}
A=$(cast wallet address "$PK")

sendR() { if [ "$RUN_LIVE" = 1 ]; then
            local out="" i
            for i in 1 2 3; do
              out=$(cast send "$@" --rpc-url "$RPC_RH" --private-key "$PK" --json 2>/dev/null) && break
              echo "  ⚠ 4663 send failed (attempt $i); retrying in $((i*8))s" >&2; sleep $((i*8))
            done
            printf '%s' "$out" | python3 -c "import json,sys; r=json.load(sys.stdin); print('  tx', r['transactionHash'][:18]+'…', 'status', r['status'])"
          else echo "  [dry] cast send $* (4663)" >&2; fi; }
sendM() { if [ "$RUN_LIVE" = 1 ]; then
            local out="" i
            for i in 1 2 3; do
              out=$(cast send "$@" --rpc-url "$RPC_MAIN" --private-key "$PK" --json 2>/dev/null) && break
              echo "  ⚠ 1597 send failed (attempt $i); retrying in $((i*8))s" >&2; sleep $((i*8))
            done
            printf '%s' "$out" | python3 -c "import json,sys; r=json.load(sys.stdin); print('  tx', r['transactionHash'][:18]+'…', 'status', r['status'])"
          else echo "  [dry] cast send $* (1597)" >&2; fi; }
depR()  { local spec="src/$1.sol:$1"
  if [ "$RUN_LIVE" = 1 ]; then forge create "$spec" --broadcast --rpc-url "$RPC_RH" --private-key "$PK" \
    ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}';
  else echo "  [dry] forge create $spec ${2:+--constructor-args $2} (4663)" >&2; echo "0xdry"; fi; }
depM()  { if [ "$RUN_LIVE" = 1 ]; then forge create "src/$1" --broadcast --rpc-url "$RPC_MAIN" --private-key "$PK" \
    ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}';
  else echo "  [dry] forge create src/$1 ${2:+--constructor-args $2} (1597)" >&2; echo "0xdry"; fi; }
mustBe() { if [ "$RUN_LIVE" = 1 ]; then
             [ "$1" = "$2" ] && echo "  ✅ $3 = $2 (precompute matched)" || { echo "❌ $3: '$1' ≠ '$2' — STOP (see the restart procedure)"; exit 1; }
           else echo "  [dry] would verify $3 precompute = $2"; fi; }
balR()  { cast balance "$1" --rpc-url "$RPC_RH" 2>/dev/null; }
balM()  { cast balance "$1" --rpc-url "$RPC_MAIN" 2>/dev/null; }
balB()  { cast balance "$1" --rpc-url "$RPC_BASE" 2>/dev/null; }
depB()  { local spec="src/$1.sol:$1"
  if [ "$RUN_LIVE" = 1 ]; then forge create "$spec" --broadcast --rpc-url "$RPC_BASE" --private-key "$PK" \
    ${2:+--constructor-args $2} 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}';
  else echo "  [dry] forge create $spec ${2:+--constructor-args $2} (Base)" >&2; echo "0xdry"; fi; }

# the old main generation (#4) from .env — captured BEFORE the run
# overwrites them; [6] conserves them in the manifest
OLD_RULES=${MAIN_RULES:-}; OLD_EXEC=${MAIN_EXECUTOR:-}; OLD_FACTORY=${MAIN_FACTORY:-}
OLD_AV=${MAIN_ASSETVAULT:-}; OLD_GV=${MAIN_GASVAULT:-}

echo "== [0] budgets and live anchors"
echo "  A = $A"
echo "  A@4663 = $(balR $A) ETH (deploys ~0.001 + tank $TANK_SEED + demo capital)"
echo "  A@1597 = $(balM $A) REACT (deploy + subscriptions + the bank deposit)"
echo "  A@Base = $(balB $A) ETH (the EntryBase deploy; gas 0.0066 gwei measured 03.12)"
if [ "$RUN_LIVE" = 1 ]; then
  # 0.0042 ETH = the redeploy-family need (deploys ~0.0006 + tank 0.0035
  # + client re-entry ~0.0001 + tail), measured from the 01.12 run
  [ "$(python3 -c "print(1 if $(balR $A) > 0.0042 else 0)")" = "1" ] || { echo "NOT ENOUGH ETH on 4663"; exit 1; }
  REACT_BANK=${MAIN_REACT_BANK:?set MAIN_REACT_BANK (the premortem number: cadence × per-react × margin)}
  [ "$(python3 -c "print(1 if $(balM $A) > $(cast from-wei $REACT_BANK) * 1.5 else 0)")" = "1" ] \
    || { echo "NOT ENOUGH REACT on 1597 (bank + deploy + subscriptions)"; exit 1; }
  echo "  REACT bank (depositTo, the burn cap) = $REACT_BANK"
fi
# live anchors: the proxy and the cron must EXIST (ask the chain, always)
[ "$(cast code $PROXY --rpc-url "$RPC_RH" | wc -c)" -gt 10 ] && echo "  ✅ callback proxy has code on 4663" || { echo "❌ no code at the 4663 proxy"; exit 1; }
[ "$(cast code $CRON_EMITTER --rpc-url "$RPC_MAIN" | wc -c)" -gt 10 ] && echo "  ✅ cron emitter has code on 1597" || { echo "❌ no code at the 1597 cron emitter"; exit 1; }
[ "$(cast code $SPOKE_BASE --rpc-url "$RPC_BASE" | wc -c)" -gt 10 ] && echo "  ✅ Across spoke has code on Base" || { echo "❌ no code at the Base spoke"; exit 1; }
BM=$(cast block-number --rpc-url "$RPC_MAIN")
CRON_HITS=$(cast logs --from-block $((BM-3000)) --to-block $BM "$CRON_SIG" --rpc-url "$RPC_MAIN" 2>/dev/null | grep -c "blockNumber" || true)
echo "  cron liveness: $CRON_HITS Cron1000 logs in the last 3000 blocks (~39 min; expect ≥1; 0 = investigate, not fatal)"

echo "== [1] precompute the brain on 1597 (nonce N; untouchable until [3])"
N=$(cast nonce "$A" --rpc-url "$RPC_MAIN")
BRAIN=$(cast compute-address "$A" --nonce "$N" --rpc-url "$RPC_MAIN" 2>/dev/null | awk '{print $NF}')
echo "  brain  N=$N  = $BRAIN"
echo "  ⚠ no 1597 transactions FROM this wallet until [3] completes"

echo "== [2] Robinhood 4663: chassis → executor → the door → tariffs → spectrum → presets"
AV=$(depR AssetVault); [ "$AV" != "0xdry" ] && [ -n "$AV" ] || { [ "$RUN_LIVE" = 1 ] && { echo "❌ AssetVault failed"; exit 1; }; }
echo "  ✅ chassis AssetVault = $AV"
FUND=$(depR GasVault); [ "$FUND" != "0xdry" ] && [ -n "$FUND" ] || { [ "$RUN_LIVE" = 1 ] && { echo "❌ GasVault failed"; exit 1; }; }
echo "  ✅ chassis GasVault  = $FUND"
EXEC=$(depR Executor "$BRAIN $PROXY $AV $FUND"); [ "$EXEC" != "0xdry" ] && [ -n "$EXEC" ] || { [ "$RUN_LIVE" = 1 ] && { echo "❌ Executor failed"; exit 1; }; }
echo "  ✅ executor = $EXEC (callback sender = the precomputed brain $BRAIN)"
sendR "$AV" 'setGasVault(address)' "$FUND"
sendR "$AV" 'authorizeExecutor(address)' "$EXEC"
sendR "$FUND" 'authorizeExecutor(address)' "$EXEC"
FACTORY=$(depR GuardSafeFactory "$EXEC $USDG $PM $QUOTER"); [ "$FACTORY" != "0xdry" ] && [ -n "$FACTORY" ] || { [ "$RUN_LIVE" = 1 ] && { echo "❌ factory failed"; exit 1; }; }
echo "  ✅ the door (factory) = $FACTORY"
echo "  -- the door IS the registry: one wire line, no registration calls"
sendR "$EXEC" 'setGuardFactory(address)' "$FACTORY"
sendR "$EXEC" 'setGuardStaleness(uint64)' "$STALENESS"
sendR "$EXEC" 'setFeeTariff(uint256,uint256)' $FEE_PER_ACTION $TANK_TARGET

echo "  -- the spectrum: 9 measured assets, band-pinned (setSpectrumAsset)"
while IFS= read -r line; do
  [ -z "$(echo "$line" | tr -d '[:space:]')" ] && continue
  tok=$(echo "$line" | awk '{print $1}'); fd=$(echo "$line" | awk '{print $2}')
  fee=$(echo "$line" | awk '{print $3}'); ts=$(echo "$line" | awk '{print $4}')
  band=$(echo "$line" | awk '{print $5}')
  sendR "$FACTORY" 'setSpectrumAsset(address,address,uint24,int24,bool,uint8)' $tok $fd $fee $ts true $band
done <<< "$SPECTRUM"
echo "  -- the risk presets (setRiskLevel ×3)"
sendR "$FACTORY" 'setRiskLevel(uint8,uint64,uint64,uint64,uint64,uint64,uint64,uint64,uint64)' $PRESET_1
sendR "$FACTORY" 'setRiskLevel(uint8,uint64,uint64,uint64,uint64,uint64,uint64,uint64,uint64)' $PRESET_2
sendR "$FACTORY" 'setRiskLevel(uint8,uint64,uint64,uint64,uint64,uint64,uint64,uint64,uint64)' $PRESET_3
echo "  -- the duty tariff (ADR-DUTY: the door refuses an unset tariff)"
sendR "$EXEC" 'setDutyTariff(uint256)' $DUTY_TARIFF
echo "  -- the measured tilt (ADR-ENTRY §6/§7: setSpectrumMeta ×9, the LIVE 03.12 run of rh-spectrum-meta.sh)"
sendR "$FACTORY" 'setSpectrumMeta(address,uint16,uint16)' 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C 10000 0  # SPY
sendR "$FACTORY" 'setSpectrumMeta(address,uint16,uint16)' 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9 9954 8  # AAPL
sendR "$FACTORY" 'setSpectrumMeta(address,uint16,uint16)' 0x322F0929c4625eD5bAd873c95208D54E1c003b2d 8506 0  # TSLA
sendR "$FACTORY" 'setSpectrumMeta(address,uint16,uint16)' 0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35 7900 0  # META
sendR "$FACTORY" 'setSpectrumMeta(address,uint16,uint16)' 0xec262a75e413fAfD0dF80480274532C79D42da09 8951 0  # MSTR
sendR "$FACTORY" 'setSpectrumMeta(address,uint16,uint16)' 0xe93237C50D904957Cf27E7B1133b510C669c2e74 11163 21  # MSFT
sendR "$FACTORY" 'setSpectrumMeta(address,uint16,uint16)' 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC 15000 17  # NVDA
sendR "$FACTORY" 'setSpectrumMeta(address,uint16,uint16)' 0xa30FA36Db767ad9eD3f7a60fC79526fB4d56D344 10150 0  # USO
sendR "$FACTORY" 'setSpectrumMeta(address,uint16,uint16)' 0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3 10000 8  # GOOGL

echo "== [3] Reactive 1597: the brain at nonce N (mustBe), then the living wires"
BRAIN_DEPLOYED=$(depM "RulesEngine.sol:RulesEngine"); [ -n "$BRAIN_DEPLOYED" ] || { [ "$RUN_LIVE" = 1 ] && { echo "❌ brain deploy failed"; exit 1; }; }
mustBe "$BRAIN_DEPLOYED" "$BRAIN" "brain"
echo "  -- init: the cron patrol subscription (rule set INACTIVE right after: ticks patrol, no callbacks)"
sendM "$BRAIN" 'initialize(address,uint256,uint256,address,uint256,uint64)' $CRON_EMITTER 1597 $CRON_TOPIC $EXEC 4663 $COOLDOWN
sendM "$BRAIN" 'setRule(uint256,uint256,bool,uint64,uint256)' 1597 $CRON_TOPIC false $COOLDOWN 4663
echo "  -- the factory channel: reactive self-onboarding on 4663"
sendM "$BRAIN" 'setGuardFactory(uint256,address)' 4663 "$FACTORY"
# note: initialize already wired executors[4663] = EXEC — no redundant setExecutor send

echo "== [3b] the tape seeding (ADR-ENTRY §2): the feeds' on-chain history into the brain"
if [ "$RUN_LIVE" = 1 ]; then
  # the full 9-feed walk (~500 rounds each, ~20-30 min; idempotent:
  # re-runs skip seeded feeds, failures are listed, never abort the family)
  MAIN_RULES="$BRAIN" RUN_LIVE=1 bash script/rh-seed-tapes.sh \
    || echo "  ⚠ seeding incomplete — re-run: MAIN_RULES=$BRAIN RUN_LIVE=1 bash script/rh-seed-tapes.sh"
else
  # rehearsal smoke: ONE feed, a short window — proves the wiring fast
  MAIN_RULES="$BRAIN" SEED_DAYS=15 bash script/rh-seed-tapes.sh \
    "TSLA 0x39eDf5ef54150A30d2C4F1b982FbB8f93050BC37 0xE7Ea55A0F579a80c7110fb30E949A416Cd7735d2" \
    || echo "  ⚠ seeding rehearsal failed"
fi

echo "== [4] funding: the executor tank (ETH) and the brain's REACT bank (depositTo)"
sendR "$EXEC" --value "$TANK_SEED"
if [ "$RUN_LIVE" = 1 ]; then
  echo "  brain REACT bank: $REACT_BANK → depositTo on SYSTEM (the burn cap)"
  sendM "$OMNI" 'depositTo(address)' "$BRAIN" --value "$REACT_BANK"
else
  echo "  [dry] cast send $OMNI 'depositTo(address)' $BRAIN --value \$MAIN_REACT_BANK (1597)"
fi

echo "== [5] positive checks (getters — never trust a deploy string)"
if [ "$RUN_LIVE" = 1 ]; then
  echo "  executor.guardFactory() (expect $FACTORY):"
  cast call "$EXEC" 'guardFactory()(address)' --rpc-url "$RPC_RH"
  echo "  factory.spectrumOf(TSLA) (expect active, feed 0x39eDf…, scale 8506, yield 0):"
  cast call "$FACTORY" 'spectrumOf(address)(bool,address,uint24,int24,uint16,uint16)' 0x322F0929c4625eD5bAd873c95208D54E1c003b2d --rpc-url "$RPC_RH"
  echo "  brain.tapeBarsOf(4663, TSLA feed) (expect > 0 — the seeded tape):"
  cast call "$BRAIN" 'tapeBarsOf(uint256,address)(uint256)' 4663 0x39eDf5ef54150A30d2C4F1b982FbB8f93050BC37 --rpc-url "$RPC_MAIN"
  echo "  factory.riskLevelOf(2) (expect active, 800/1500/2500):"
  cast call "$FACTORY" 'riskLevelOf(uint8)(bool,uint64,uint64,uint64,uint64,uint64,uint64,uint64)' 2 --rpc-url "$RPC_RH"
  echo "  brain.guardFactories(4663) (expect $FACTORY):"
  cast call "$BRAIN" 'guardFactories(uint256)(address)' 4663 --rpc-url "$RPC_MAIN"
  echo "  brain.initialized() (expect true):"
  cast call "$BRAIN" 'initialized()(bool)' --rpc-url "$RPC_MAIN"
  echo "  executor tank (expect ~$TANK_SEED): $(balR $EXEC) ETH"
else
  echo "  [dry] getters skipped (contracts not deployed in rehearsal)"
fi

echo "== [5b] verification (4663: Blockscout; 1597: the anvil byte-compare recipe)"
if [ "$RUN_LIVE" = 1 ]; then
  # spec contains a colon — the pairs are pipe-separated, args last (may have spaces)
  while IFS='|' read -r name addr spec cargs; do
    [ -z "$name" ] && continue
    echo "  verify $name @ $addr …"
    forge verify-contract "$addr" "$spec" --chain 4663 --verifier blockscout \
      --verifier-url https://robinhoodchain.blockscout.com/api \
      ${cargs:+--constructor-args $cargs} 2>&1 | tail -1 \
      || echo "  ⚠ $name verification failed — retry via the Blockscout UI (non-fatal)"
  done <<PAIRS
Executor|$EXEC|src/Executor.sol:Executor|$BRAIN $PROXY $AV $FUND
GuardSafeFactory|$FACTORY|src/GuardSafeFactory.sol:GuardSafeFactory|$EXEC $USDG $PM $QUOTER
AssetVault|$AV|src/AssetVault.sol:AssetVault|
GasVault|$FUND|src/GasVault.sol:GasVault|
PAIRS
  echo "  1597 brain: the deterministic re-deploy byte-compare (anvil, the house recipe)"
  ANVIL_PORT=8599
  anvil --port $ANVIL_PORT --silent & ANVIL_PID=$!
  sleep 2
  ANVIL_RPC=http://127.0.0.1:$ANVIL_PORT
  # balance via the anvil rpc (no keys needed), nonce padded with self-sends
  cast rpc --rpc-url "$ANVIL_RPC" anvil_setBalance "$A" 0x8ac7230489e80000 >/dev/null 2>&1 || true # 10 ETH
  for i in $(seq 1 $N); do cast send "$A" --value 0 --private-key "$PK" --rpc-url "$ANVIL_RPC" >/dev/null 2>&1; done
  BRAIN_LOCAL=$(forge create "src/RulesEngine.sol:RulesEngine" --broadcast --rpc-url "$ANVIL_RPC" --private-key "$PK" 2>&1 | grep -aoE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}')
  LOC=$(cast code "$BRAIN_LOCAL" --rpc-url "$ANVIL_RPC" 2>/dev/null || echo "gone")
  kill $ANVIL_PID 2>/dev/null || true
  ON=$(cast code "$BRAIN" --rpc-url "$RPC_MAIN")
  if [ "$BRAIN_LOCAL" = "$BRAIN" ]; then
    [ "$ON" = "$LOC" ] && echo "  ✅ brain runtime code matches the deterministic re-deploy" \
                         || echo "  ⚠ byte compare mismatch — investigate BEFORE onboarding clients"
  else
    echo "  ⚠ anvil re-deploy address mismatch (nonce drift? local=$BRAIN_LOCAL live=$BRAIN)"
  fi
else
  echo "  [dry] verification is a live-run step"
fi

echo "== [5c] Base 8453: the one-signature entry lane (EntryBase, the Across seam)"
ENTRY=$(depB EntryBase "$USDC_BASE $SPOKE_BASE $USDG 4663 $ENTRY_FEE"); [ "$ENTRY" != "0xdry" ] && [ -n "$ENTRY" ] || { [ "$RUN_LIVE" = 1 ] && { echo "❌ EntryBase deploy failed (the family stands — retry the lane after a Base top-up)"; }; }
echo "  ✅ entry lane = $ENTRY (usdc in, the typed Across order out, recipient = the signer only)"
if [ "$RUN_LIVE" = 1 ] && [ -n "$ENTRY" ] && [ "$ENTRY" != "0xdry" ]; then
  echo "  entry.feeFlat() (expect $ENTRY_FEE):"
  cast call "$ENTRY" 'feeFlat()(uint256)' --rpc-url "$RPC_BASE"
  echo "  entry.spoke() (expect $SPOKE_BASE):"
  cast call "$ENTRY" 'spoke()(address)' --rpc-url "$RPC_BASE"
  echo "  entry.destinationChainId() (expect 4663):"
  cast call "$ENTRY" 'destinationChainId()(uint256)' --rpc-url "$RPC_BASE"
  forge verify-contract "$ENTRY" "src/EntryBase.sol:EntryBase" --chain 8453 --verifier blockscout \
    --verifier-url https://base.blockscout.com/api \
    --constructor-args "$USDC_BASE $SPOKE_BASE $USDG 4663 $ENTRY_FEE" 2>&1 | tail -1 \
    || echo "  ⚠ EntryBase verification failed — retry via the Blockscout UI (non-fatal)"
else
  echo "  [dry] the Base getters are live-run steps"
fi

echo "== [6] artifacts: .env (MAIN_*), deployments.json (the #5 main generation + Base, #4 conserved)"
upsert() { if grep -q "^$1=" .env 2>/dev/null; then sed -i "s|^$1=.*|$1=$2|" .env; else printf '%s\n' "$1=$2" >> .env; fi; }
if [ "$RUN_LIVE" = 1 ]; then
  upsert MAIN_RULES "$BRAIN"; upsert MAIN_EXECUTOR "$EXEC"; upsert MAIN_FACTORY "$FACTORY"
  upsert MAIN_ASSETVAULT "$AV"; upsert MAIN_GASVAULT "$FUND"; upsert MAIN_PROXY "$PROXY"
  upsert MAIN_ENTRY "$ENTRY"; upsert MAIN_SPOKE "$SPOKE_BASE"; upsert BASE_RPC "$RPC_BASE"
  python3 - "$BRAIN" "$EXEC" "$FACTORY" "$AV" "$FUND" "$ENTRY" "$SPOKE_BASE" \
    "$OLD_RULES" "$OLD_EXEC" "$OLD_FACTORY" "$OLD_AV" "$OLD_GV" <<'PYEOF'
import json, sys, datetime
brain, exec_, factory, av, fund, entry, spoke = sys.argv[1:8]
old = [a for a in sys.argv[8:13] if a]
p = "deployments.json"
d = json.load(open(p))
d["updated"] = "2026-12-03"
d["chains"]["8453"] = {
    "name": "Base (mainnet)",
    "rpc": "https://mainnet.base.org",
    "explorer": "https://base.blockscout.com",
}
# the #4 main generation is conserved (decommissioned: unsubscribed,
# its SYSTEM reserves sunk — the vendor keeps unwithdrawn reserves)
for c in d["contracts"]:
    if c["address"] in old and c["status"] == "live":
        c["status"] = "conserved"
        c["description"] += " Superseded by the #5 redeploy 03.12 (trend core, duty, the entry lane); decommissioned by unsubscription."
def entry_row(name, role, chain, addr, desc, sem):
    return {"name": name, "role": role, "chainId": chain, "address": addr,
            "generation": "main", "status": "live", "description": desc, "semantics": sem}
have = {c["address"] for c in d["contracts"]}
for e in [
    entry_row("RulesEngine", "brain (the guard guardian)", 1597, brain,
              "The mainnet brain #5: the 1597 cron staleness patrol, per-client price ladders (trend core), gas-chunked guardAction orders, the factory onboarding channel, the seeded tapes.", "initialized()"),
    entry_row("Executor", "executor (guard vertical)", 4663, exec_,
              "Re-verifies NOW (freshness, bound) and acts through the clients' safes; admission pulled from the door at action time; the USDG fee income path; the dividend deferral window.", "guardFactory()"),
    entry_row("GuardSafeFactory", "the client's door", 4663, factory,
              "Spectrum admission (9 measured assets + the measured tilt: vol scale, accrued yield), three risk presets, client-owned GuardVaults, the vaultKnown registry the executor pulls.", "onboardingPaused()"),
    entry_row("AssetVault", "chassis pool safe", 4663, av,
              "The constructor's first pool-family safe on 4663 (dormant on main: the guard vertical is the family).", "poolAdapterCount()"),
    entry_row("GasVault", "chassis fund", 4663, fund,
              "The margin sweep receiver (dormant on main: guard fees are USDG-denominated, extracted via the executor's withdrawGuardFees).", "treasury()"),
    entry_row("EntryBase", "the one-signature entry", 8453, entry,
              "The client's USDC permit pulls, the flat fee carves (the registry: fixes only, zero percent; the free door by default), the net rides the typed on-chain Across order (depositV3Now) to the signer's own address on 4663 — never reroutable, principal never rests here (P5).", "feeFlat()"),
]:
    if e["address"] not in have:
        d["contracts"].append(e)
json.dump(d, open(p, "w"), indent=2, ensure_ascii=False)
print("  deployments.json: the #5 generation written (%d contracts, %d conserved)" % (len(d["contracts"]), len(old)))
PYEOF
  echo "  next: forge test --match-contract DeploymentsManifestTest  (MAIN_RPC=$RPC_MAIN RH_RPC=$RPC_RH BASE_RPC=$RPC_BASE)"
else
  echo "  [dry] .env and deployments.json untouched in rehearsal"
fi

echo "== [7] remainder: A@4663 $(balR $A) ETH / A@1597 $(balM $A) REACT / A@Base $(balB $A) ETH"
echo "== next: the client runbook (client #1):"
echo "   1. the exit leg: USDG on 4663 → the Across spoke (or Relay) → USDC at the client's own Base address"
echo "   2. the ONE signature: EntryBase.enter(level, amount, minOut, permit) — the fee carves,"
echo "      the net rides the typed on-chain order, the recipient is the signer, fillers deliver USDG in ~1s"
echo "   3. the completion: createGuardSafeFor ×N by rank (script/rh-entry-rank.sh) + the deposits"
echo "   4. evidence: EntryOrdered + FundsDeposited (Base) → FilledRelay (4663) → GuardSafeCreated → the brain arms"
