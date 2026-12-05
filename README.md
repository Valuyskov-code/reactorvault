# ReactorVault

**A 24/7 risk guardian for tokenized equities on Robinhood Chain,
built on [Reactive Network](https://reactive.network).** Tokenized
equities trade around the clock while the reference market sleeps —
a position needs a guard that never sleeps. *Set it and forget it.*

**Live landing:** <https://valuyskov-code.github.io/reactorvault/> — the consumer-facing
page with a portfolio checker that reads the live chain.

[![CI](https://github.com/Valuyskov-code/reactorvault/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Valuyskov-code/reactorvault/actions/workflows/ci.yml)

The project grew one layer at a time: a watchdog patrol that keeps
the system alive, a self-healing vault economy that pays its own
gas, and now the risk guardian — the brain computes WHEN from price
history, the executor verifies NOW against the live feed, the guard
safe decides HOW MUCH. The vault stand (Lasna + Sepolia, live since
19.11) is the chassis economy the guardian runs on.

> Built for the **Reactive Omni Buildathon**, track *Set It and Forget It*.

## Built for humans and their financial agents

The same surface serves a person and a machine acting for that person
(the two-user model):

- **The ABI is the agent's interface.** Every value the system decides
  by is a public getter; every action is a typed call with a declared
  schema. No dashboard, no API keys, no auth — a wallet and the ABI
  are the whole SDK; an EIP-7702-delegated account drives the same
  calls unchanged.
- **Events are the push channel.** The manifest's `events` section
  lists every emitted event with its topic0 and a plain-English
  meaning — subscribe to a topic0 on the contract's chain and an
  agent learns about `EntryPlanned`, `LowGas` or `SeatCompleted`
  before any dashboard renders them.
- **One signature to onboard a client** — a permit plus a typed
  cross-chain order, the shape agents sign natively. One call on the
  client's own safe to exit — always available, nothing blocks it.
- **The guard rails live in the contracts**, not in an operator's
  discipline: a hard fee cap an agent cannot talk its way past, rules
  changed only by the owner, an executor that listens only to the
  brain. This is the programmatic-constraints approach the
  [Ethereum Foundation describes for autonomous agents](https://ethereum.org/en/ai-agents/):
  a hijacked or buggy agent can trip an alarm, but it cannot burn the
  client's funds on fees or move money past the boundary.

Broker-side agent tooling can describe risk in words (Robinhood's MCP
list ships an analyze-concentration-risk tool); the boundary that
holds at 3 a.m. on a Sunday is enforcement — and enforcement lives
here, in contracts that never sleep.

The [ERC-8196 policy-vocabulary map](docs/erc-8196-alignment.md) shows
where these enforced guardrails sit relative to the agent-wallet standard
(a vocabulary alignment, not a compliance claim), and the
[client-surface ABI bundle](abi/index.json) ships the six contracts an
agent-as-client calls.

For agents that speak MCP, a minimal **read-only server ships in the repo**:
`python3 script/mcp-server.py` (zero dependencies, stdio, the stateless
2026-07-28 revision) — tools: `get_manifest`, `get_portfolio` (live balances
off the public chain), `get_entry_recipe`. Card:
[docs/mcp-server-card.json](docs/mcp-server-card.json).

## The risk guardian (Robinhood Chain, 4663)

The guard slice reuses the platform's chassis on the equity chain:

- **The brain computes WHEN** — guard rules per feed keyed by
  (chainId, emitter); the anchor is `max(entry, HWM)` — capital
  protection and the trailing floor in one mechanism — with three
  rungs from it: warn → trim to the target share, mid → exit half,
  hard → exit all. Deepening bypasses the cooldown; a stale feed
  pauses the rule and a fresh answer resumes it.
- **The executor verifies NOW** — at delivery it re-checks the live
  feed answer, freshness, the pause flag and the EXIT bound; a
  recovered price is a quiet skip, not a paid panic.
- **The guard safe decides HOW MUCH** — `GuardVault`, the two-sided
  safe (stock + stable, real decimals), band no-ops, bounded swaps
  with a minOut slippage guard; the exit always works.
- **The feed registry** (`script/feed-registry.sh`) joins the
  official Chainlink RDD with the Robinhood asset registry and
  live-verifies every pair on 4663.

**The 4663 mainnet stand is LIVE (since 01.12):** the Reactive 1597
brain, the 4663 executor, the v3 door and the client guard safes,
plus the keep-alive pair (watchdog + fuel depot) — every address in
`deployments.json` ("main"), kept honest by the manifest test with
live RPC cross-checks.

## One-signature entry, autonomous completion (live 03.12)

A retail client's whole path is one signature away:

1. **Base, one signature** — `EntryBase.enter()` pulls the client's
   USDC via permit, carves a flat fee, and places a typed Across
   order whose recipient is the finisher and whose message carries
   `(client, risk level)`.
2. **4663, composable fill** — the spoke delivers the fill to the
   finisher (`CapitalArrived`), the client's USDG credit.
3. **1597, reactive** — the entry brain orders the rank callback; the
   rank reads the strict Donchian windows off its seeded day tapes
   (chain-only inputs, zero operator arithmetic) and picks the
   top-N assets.
4. **4663, the seats** — the finisher creates client-owned guard
   safes through the door, buys the picked assets, deposits both
   legs; one seat per callback plus a permissionless `step()` crank
   (idempotent, `SeatDone` cuts duplicates).
5. **The exit always works** — `withdrawAll` on the client's own
   safe, client key only.

Proven live 03.12 (client-2, $12.25 in): fill → rank → 2 seats
(AAPL+SPY) with the plan landing **11 blocks (~1.1 s) after the
fill's capital arrival event**; and 04.12: the same client's
withdrawAll round-trip — 4 safes, every leg green. The lane v2
(04.12, brain-2/finisher-2/EntryBase v2c) ships the 04.12 seat-count
fix — the count rides in the event DATA, not an indexed topic — and
the $10 re-entry runs through it.

## The chassis: how it works (C4 container view)

```
                    Sepolia (destination chain)                Reactive Lasna (reactive chain)
 ┌────────────────────────────────────────────────┐   ┌─────────────────────────────────────────────┐
 │                                                │   │                                             │
 │ client ──ETH──▶ ┌────────────────────┐         │   │  ┌──────────────┐   react()   ┌───────────┐ │
 │  (entry free,   │ AssetVault (safe)  │         │   │  │ RulesEngine  │◀───────────│ any event │ │
 │   0% of deposit)│ fees accrue →      │         │   │  │ (brain)      │            └───────────┘ │
 │                 │ settle at cash     │         │   │  └──────┬───────┘                          │
 │                 │ events; hard cap   │         │   │         │ callback (the only sender)        │
 │                 └────────┬───────────┘         │   │         ▼                                  │
 │  ┌───────────────┐      │ capital transit      │   │  ┌──────────────┐                           │
 │  │ Executor v3   │◀──── callback ──────────────┼───┤  │ FuelConverter│── HorizonAlert ──┐        │
 │  │ bills served  │  rebalance + billing        │   │  └──────────────┘                 ▼        │
 │  │ safes; sweeps │      ▲ margin               │   │  ┌──────────────┐  buyFuel    ┌──────────┐│
 │  └───────┬───────┘      │                       │   │  │ ReliefFund   │◀─callback───│FuelBuyer ││
 │          │ deploy/recall│                       │   │  │ (fuel depot) │──lREACT──▶  └──────────┘│
 │  ┌───────▼────────┐  ┌──┴──────────────┐        │   │  └──────────────┘  feeds all   ▲ pulls    │
 │  │ pool adapters  │  │ GasVault        │        │   │  ┌──────────────┐  reactive    │ from the │
 │  │ Aave / Morpho  │  │ (the fund: REACT│────────┼───┼─▶│ Watchdog     │  contracts   │ fund     │
 │  └────────────────┘  │ half + execution│        │   │  │ (patrol)     │  cron patrol+cry        │
 │  ┌────────────────┐  │ half)           │        │   │  └──────────────┘                         │ │
 │  │ OneToOneOracle │  └─────────────────┘        │   │                                             │
 │  └────────────────┘                             │   │                                             │
 └────────────────────────────────────────────────┘   └─────────────────────────────────────────────┘
```

1. **The safe** (`AssetVault`, destination chain) takes a native-ETH
   deposit — the entry is free, zero percent of the deposit in any form.
   Accounting invariant:
   `balance + feesPaidOut + treasurySent + totalInPools ≡ totalDeposited`
   — fuzz-tested. The **fund** (`GasVault`) is the two-halves treasury:
   a REACT-obligations half (the depot feeds the reactive side directly)
   and an execution half; invariant `treasury ≡ balance`.
2. **The brain** (`RulesEngine`, Reactive) subscribes to events and
   fires `rebalance` callbacks. Product logic only — no cash handling.
3. **Pay on delivery** (ADR-GAS): every served action is billed to its
   safe as an ACCRUAL — no transfer at action time, a fully staked safe
   cannot fail to pay. Fees settle at cash events (deposit, redeem,
   capital transit); an anomalous charge is auto-refused by the safe
   (hard cap); a settlement buffer always stays in cash. The executor's
   tank self-sustains; everything above the tank target is swept into
   the fund as margin.
4. **The depot** (`ReliefFund`, Lasna) holds lREACT and feeds every
   reactive contract by real numbers (`reserves − debts` on the SYSTEM
   contract). Feeding is a data registry — a new ward is a record, not
   code.
5. **The watchdog** (`Watchdog`, Reactive) patrols on a Cron10000
   alarm and relays `LowGas` cries; zero cost when everything is fine.
6. **The auto-faucet** (`FuelConverter` + `FuelBuyer`) turns the ETH
   fund into lREACT: when the depot's horizon drops below 30 days, the
   converter orders a purchase; on mainnet the same slot is a
   Uniswap+bridge adapter.

The system is designed so that no single quiet failure kills it:
reactive gas is prepaid as SYSTEM debt, every tank has a cry threshold,
the watchdog re-checks by real numbers, and the faucet refuels the
depot autonomously.

## Contracts

| Contract | File | Chain | Role |
|---|---|---|---|
| `AssetVault` | `src/AssetVault.sol` | Sepolia | ETH safe: free entry, accrued fees, hard cap, settlement buffer, invariant accounting |
| `GasVault` | `src/GasVault.sol` | Sepolia | the fund: margin intake, buyer pulls (spend ≤ earned), invariant treasury ≡ balance |
| `Executor` | `src/Executor.sol` | Sepolia | callback receiver: rebalance + per-action billing + margin sweep (brain is the only sender) |
| `GuardVault` | `src/GuardVault.sol` | Robinhood 4663 | the two-sided guard safe (stock + stable): real-decimals share math, band no-ops, bounded swaps, the exit always works |
| `AavePoolAdapter` / `MorphoPoolAdapter` | `src/adapters/` | Sepolia | pool plugins (IPoolAdapter); capital transits through the safe |
| `OneToOneOracle` | `src/OneToOneOracle.sol` | Sepolia | fixed 1:1 rate source for the demo market |
| `FuelBuyer` | `src/FuelBuyer.sol` | Sepolia | pulls purchase funds from the fund itself → faucet/DEX → lREACT to the depot |
| `RulesEngine` | `src/RulesEngine.sol` | Reactive | event rules → callbacks; idempotent, cooldowns, gas cry |
| `FuelConverter` | `src/FuelConverter.sol` | Reactive | depot horizon listener → purchase orders |
| `ReliefFund` | `src/ReliefFund.sol` | Lasna | fuel depot: ward registry, real-number feeding, horizon alerts |
| `Watchdog` | `src/Watchdog.sol` | Lasna/Reactive | cron patrol + cry relay, zero idle cost |

### Live testnet stand (checked 25.11 — the W2.2 generation; superseded by the W3 pay-on-delivery family at the next redeploy)

All deployed addresses, chain endpoints and the event topic0 index live in
**`deployments.json`** — the machine-readable single source of truth. It is
kept honest by `test/DeploymentsManifest.t.sol`: schema and public-artifact
hygiene offline, and a live cross-check (with `LASNA_RPC`/`SEPOLIA_RPC` set)
that every address has code and its role getter answers. This README never
duplicates it — two copies of a fact drift apart, and an agent trusts the
stale copy.

For agents, the `events` section of the manifest is the push channel:
subscribe to a topic0 on the contract's chain and you learn about `LowGas`,
`Rebalanced` or `VaultUnpaid` before any dashboard renders them. All state is
public on-chain — no API keys, no auth.

End-to-end proof (deploy-day loop, tx hashes in the buildathon
evidence): a deposit → the brain reacts (Lasna) → callback → the
executor rebalances (Sepolia) → the capital is placed in Aave WETH
through the pool adapter. The alarm-clock rule (cron, daily cooldown)
re-checks rates locally at execution time and moves capital only above
a 1% APY spread.

## Quickstart (the live mainnet family, an hour from zero)

The trail the demo family walked — every script is self-documenting,
rehearsal-first (no `RUN_LIVE=1` → read-only echo), and idempotent:

```bash
git clone --recurse-submodules https://github.com/Valuyskov-code/reactorvault
cd reactorvault
forge build && forge test        # 398 tests, no RPC keys required

# Fund the deployer EOA: REACT on 1597 (mainnet faucet/exchange),
# ETH on 4663 and Base. Key in the secret store, env is transport:
export DEPLOYER_PRIVATE_KEY=$(cat ~/.secrets/deployer)

# 1. The guard family: brain (1597) + executor + door + chassis (4663)
script/deploy-guard-main.sh
# 2. The keep-alive pair: watchdog + fuel depot (1597), the depot's
#    wards feed the brain by real numbers (reserves − debts)
script/deploy-guard-keepers.sh
# 3. The entry lane: finisher (4663) + brain-2 (1597, nonce latch) +
#    EntryBase (Base). No bootstrap — the depot ward feeds brain-2
script/deploy-entry-completion2.sh
# 4. Seed the day tapes (the rank's strict windows; idempotent)
RUN_LIVE=1 ENTRY_BRAIN=<brain-2> script/rh-seed-tapes.sh

# 5. A client enters: USDC on Base, one signature (permit + typed
#    Across order) — the lane completes into guard safes on 4663
# 6. The exit: withdrawAll on the client's own safe, client key only
```

Health: `script/main-sensor.sh` (GREEN/RED by real numbers, every
threshold is a measured burn or a wired policy). Live cross-check of
the whole manifest: `MAIN_RPC=… RH_RPC=… BASE_RPC=… forge test
--match-contract DeploymentsManifestTest`.

## The testnet stand (an hour, from zero)

```bash
# 1. Build and test (Foundry; unit + invariant suites, no RPC needed)
forge build && forge test          # 398 tests offline + 7 RPC-gated live checks
SEPOLIA_RPC=… MAINNET_RPC=… RH_RPC=… forge test --match-path 'test/fork/*'   # fork suite vs live chains (optional, skips without env)
LASNA_RPC=… SEPOLIA_RPC=… forge test --match-contract DeploymentsManifestTest   # manifest vs live chains

# 2. Faucets: Lasna lREACT (https://dev.reactive.network) + Sepolia ETH.
#    Fund one deployer EOA on both chains.

# 3. Configure (the key lives in your secret store, env is transport)
cp .env.example .env               # fill DEPLOYER_PRIVATE_KEY
export DEPLOYER_PRIVATE_KEY=$(cat ~/.secrets/deployer)

# 4. Optional but recommended: the minimal cross-chain probe
#    (subscription → react → callback delivery mechanics reference)
script/deploy-probe.sh

# 5. Deploy the family: destination trio (safe/battery/buyer…), then the
#    Lasna side (depot, watchdog, converter) — every cross-chain address
#    is precomputed and verified against the deployed one; wiring last.
script/deploy-w2.sh && script/deploy-w21-fund.sh && script/wire-w2.sh

# 6. Prove the loop: send a small deposit to your AssetVault and watch
#    the rebalance land (Lasna react → Sepolia callback), or run the
#    sensor-free check: cast call the executor's rebalanceCount().
```

Every script has a self-documenting header — read it before running.
Deploy gas is auto-estimated (never capped: a capped `forge create`
burns a nonce and kills precompute — a lesson paid for on 09.11).

## Build & test

```bash
forge build
forge test        # 398 tests (45 suites: unit + invariant + fuzz), no RPC keys required
```

Fork tests (9 suites) run against live chains when
`SEPOLIA_RPC`/`MAINNET_RPC`/`RH_RPC` are set —
they assert real gas budgets of the heaviest path (a full Aave→Morpho
rebalance delivered by the live callback proxy).

## Design notes

- **Callback authorization** follows the network's delivery canon: the
  callback arrives from the proxy (`msg.sender`), with the first
  payload slot injected as the source address. Guards check both;
  tests emulate the live delivery.
- **Reactive gas is SYSTEM debt**, not address balance: feeding is a
  `depositTo`, never a plain transfer; every tank monitors
  `reserves − debts` on-chain.
- **Idempotency everywhere**: duplicate event deliveries (cross-chain
  norm) are cut by `(chainId, blockNumber, topic0)` sets.
- **Uniswap patterns** applied where they fit: invariants checked at the
  end of operations, singleton mechanics vs product plugins,
  `NoDelegateCall` on owner paths, events before external calls (the
  settlement-call exception is documented and guarded — recall is
  atomic, a failed settlement reverts the whole operation).
- **Capital transits through the safe**: pool adapters are plugins
  (`IPoolAdapter`); the executor compares normalized WAD/yr rates
  locally at execution time and only orchestrates `deployToPool` /
  `recallFromPool` — it never holds capital. Settlement is strict: a
  recalled adapter must return exactly the recalled ETH inside the call.
- **Demo yield lever (disclosed)**: the second pool is an own
  WETH/WETH Morpho market with a fixed 1:1 oracle (price is a
  mathematical identity — nothing to manipulate) whose supply rate is
  driven by the operator borrowing against their own collateral. The
  yield is real mechanics funded by the operator — a demo-scale
  instrument, not organic market yield; production targets organic
  markets (Aave/Compound/public Morpho vaults). No mainnet same-asset
  market precedent is claimed. Note: Morpho governance may set a market
  fee up to 25% (paid to the protocol, not us) — a documented property
  of the singleton we accept on the testnet.

## The keep-alive economics (live)

The inner loop is autonomous on chain: the depot (ReliefFund) feeds
every ward by real `reserves − debts` numbers, the watchdog patrols on
a cron tick. The **outer loop** — turning the operator's USDC float
into fuel before the horizon bites — closed live 04.12: the measured
full path (USDC → wREACT on Uniswap v4 → the Reactive Token Portal →
native REACT at the depot) ran as a real transaction: **$1.56 became
842.85 REACT, a year of family burn**. The autonomous version is the
`RefuelConverter` (1597: one ear on the depot's horizon) +
`RefuelBuyer` (Base: the PoolManager swap + the portal hop) pair —
the depot refills itself before the burn cap bites. Measured burn:
~2.5 REACT/day for the whole live family; at the current REACT price
that is ~$0.13/month — the $0.15/seat duty tariff covers it at two
seats, so the demo stand is already self-sustaining.

## Live numbers (measured, not modeled)

- **The completion lane's latency (03.12, live):** the client's
  capital arrived → the entry plan landed **11 blocks (~1.1 s)
  later** — a cross-chain round trip (4663 event → 1597 react → 4663
  callback) measured off the actual receipts.
- **The capital round trip (04.12, live):** two clients, $24.8
  total — withdrawAll from 4 guard safes, 6 adapter swaps, the
  surplus converted to ETH — **every leg status 1, total friction
  ≈ $0.5** (swap slippage on the surplus leg measured at 0.06%).
- **The exit is the invariant:** every safe's `withdrawAll` was
  exercised live on 02.12 (family #4) and again on 04.12 (family #5)
  — the money always comes out, the guard only ever trims.
- **Ladder presets (backtest, disclosed):** 5 years of daily closes,
  9 tickers, 27 (ticker × level) pairs — the tightest preset cuts
  max drawdown of the wildest names by 60+ points at a visible
  cost (details: the measured drawdown/cost tables — regenerate
  them with `script/rh-ladder-validate.sh`). Frequency is sane:
  median 3–4 exits a year.
- **The keep-alive economics (live):** the family burns ~2.5
  REACT/day; the depot holds 10 REACT and feeds wards by real
  `reserves − debts` numbers — horizon ≈ 7 days at demo scale,
  refuel is a one-transaction top-up.

## The live evidence trail (the causal tape)

Every claim below is a transaction, with the hash. The chain of
"origin event → reactive brain → callback on the destination chain"
is exactly what the judges count — here is where each link was proven
live. The machine-readable version of this trail is `docs/tape.json`
(refreshed from the chains by `script/showcase-tape.sh`);
`docs/index.html` renders it as a one-file landing page.

**The autonomous entry circle (04.12, client-2, zero manual steps
after the $10 deposit):** the Across relay `0xe9b0df67…` → the brain
orders the plan (1597) → `EntryPlanned` two seats at block 129828110
→ `SeatsOrdered` at block 11374289 → vendor callbacks deliver →
`SeatCompleted` ×2 at blocks 129828118 / 129828131 — **+8 / +13
blocks from plan to completion**, both guard safes armed by the
brain. The earlier client-1 run needed one manual crank step; the
v2 fix (seat-count in the callback data) removed it — the same
circle then ran fully hands-off.

**The exit invariant, exercised three times:** 02.12 (family #4,
`0xf3c57b47…`, `0xe9cdc356…`), 04.12 morning (four safes, $24.8
reconciled to the cent: `0xe6f5ffe9…`, `0x3ec41ea9…`, `0xc2d0785a…`,
`0x495e0c5b…`), 04.12 evening (the SPY seats, `withdrawAll` again).
Money always comes out.

**The fuel contour (04.12, live):** the converter pair v11 —
the buyer pulled $2 of float through Uniswap v4 and the vendor
bridge onto the depot: `0x0472bfd7…` — 830.85 → 1965.92 REACT
(~2.5 years of family burn). The auto-trigger (the depot's
horizon cry) is armed and honestly silent: a full depot is the
"forget it" state, not a gap.

**A live market tick reached the brain (04.12 20:03 UTC):** the
AAPL oracle answered 345.44 (origin tx `0x03cac946…`) → the
Reactive Network delivered the reaction to the brain
(`0x49a13807…`, charged, one system log). The delivery works end
to end; the reaction reverted on a decode seam — the live emitter
indexes its args, the decoder expected the classic layout —
caught by a red test the same hour, fixed, and re-deployed as
brain #7 (contract `0x10f569bb…`) with both layouts covered,
subscriptions re-wired to the real emitters. **The first tick on #7 lands
Monday 14:30 UTC** (equity feeds sleep over the weekend —
measured, not assumed): the seats are armed and the honest stops
are set; the live sale proof follows the market open.

**The two-sided baskets, restored by the clients' own keys (04.12
evening):** $1.1 of stable swapped into SPY per seat through the
door adapter — `0xefbc2863…` (client-1), `0x50fc882a…` (client-2) —
so the guard has something to sell when the boundary breaks.

**The keep-alive, unattended (04.12 night → 05.12):** the depot's
patrol fed the family 17 times (up from 12), re-filled the brain's
bank on its own at 17:53 UTC when it dipped below the floor, and
the fee-pipe keeper (cron) swept nothing — $0.019 accrued against
the $1 sweep threshold, exactly the designed silence.

## Status & roadmap

- [x] Mainnet family (1597 + 4663, live since 03.12): the trend
      core (Turtle/Donchian windows), the duty tariff, the band door
      v3, 4 client guard seats armed by reactive onboarding, the
      keep-alive pair (watchdog + depot) on real-number feeding;
      the brain redeployed as #7 on 04.12 (the deaf-ear fix stack:
      topic typo → emitter rewire → the live indexed-layout decoder,
      red-test-first), the fee-pipe keeper cron live 05.12
- [x] The one-signature entry lane (live 03.12, v2 on 04.12): the
      full client circle — enter on Base, complete on 4663, exit by
      client key — proven twice with real money ($12.25 and the
      $24.8 round trip); lane v2 ships the seat-count fix

- [x] W2: full family live on Lasna testnet + Sepolia, end-to-end
      deposit→reaction cycle, auto-faucet primed (first live cron feed
      11.11: the reborn watchdog fed the depot, converter ordered fuel)
- [x] W2 revision (code, fork-tested against live Sepolia): lending
      pools — AavePoolAdapter + MorphoPoolAdapter on an own market, vault
      pool accounting (`balance + inPools + treasury == tracked`),
      rate-driven rebalance with a spread gate, bootstrap-cry fix
- [x] The risk guardian in code (25.11): guard rules in the brain,
      the two-sided guard safe and the Robinhood feed registry (see
      *The risk guardian* above) — the 4663 mainnet stand is the next
      step (planned 28-30.11)
- [x] W3: engineering pass + gas-economy rework — "pay on delivery":
      an action pays for itself (fees accrued as accounting entries,
      collected at cash events — deposit, redeem, capital transit);
      no prepaid gas pockets, no fixed % of deposits — fixed,
      cost-based fees only (gas units × current gas price × margin);
      a settlement buffer always stays free in the safe; an anomalous
      fee is auto-refused by the safe itself; the treasury is split
      into a REACT-obligations half and an execution half. Shipped as
      the main-family chassis (1597 + 4663, live since 01.12); the
      Sepolia testnet stand stays W2.2
- [ ] Production pass: the autonomous refuel adapter end to end (armed
      — a full depot is the quiet state, not a gap), multi-token
      entry, organic yield markets, audits

## Security

Unaudited, demo-scale mainnet stand. Not production-ready; do not
deposit funds you cannot afford to lose.

## License

MIT — see [LICENSE](./LICENSE).
