# AGENTS.md

Notes for AI coding agents working in this repository.

## Project orientation

ReactorVault — a 24/7 on-chain risk guardian for tokenized equities:
Reactive Network (the brain) + Robinhood Chain (the guard safes) +
Base (the entry lane). Solidity 0.8.29, Foundry. The README is the
product story; `deployments.json` is the machine-readable single
source of deployed addresses and event topics — link to it, never
duplicate a fact from it.

## Build and test

```bash
git clone --recurse-submodules https://github.com/Valuyskov-code/reactorvault
cd reactorvault
forge build
forge test                 # 398 tests, no RPC keys required
forge fmt                  # run before committing; CI enforces --check
```

One suite / one test:

```bash
forge test --match-path test/GuardRules.t.sol
forge test --match-test testSetGuardRule_SubscribesAndStores
```

Fork and live suites (skip without env):

```bash
SEPOLIA_RPC=… MAINNET_RPC=… RH_RPC=… forge test --match-path 'test/fork/*'
LASNA_RPC=… SEPOLIA_RPC=… MAIN_RPC=… RH_RPC=… BASE_RPC=… forge test --match-contract DeploymentsManifestTest
```

## Conventions

- A behavior change ships with a test. A red test means fix the
  implementation — never weaken the test or its threshold.
- Deploy scripts in `script/` are self-documenting and
  rehearsal-first: without `RUN_LIVE=1` they echo and change nothing.
  Read the header before running one.
- Addresses come from `deployments.json` or the chain — never from
  memory or chat.
- One logical change per commit, commit messages in English, `forge
  fmt` before committing.

## Boundaries

- Secrets live outside the repo (a secret store, mode 600) — env vars
  are transport only. Never commit keys or private data; `.env` is
  gitignored and stays that way.
- Do not edit `deployments.json` without running the manifest test
  afterwards.
