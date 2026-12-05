# ERC-8196 alignment — the policy vocabulary map

[ERC-8196](https://eips.ethereum.org/EIPS/eip-8196) (status: **Final**,
Standards Track, ERC; created 2026-03-14) defines the policy-bound **wallet**
layer for autonomous AI agents: transactions execute only with cryptographic
proof that the action complies with the owner's policy, with an immutable
audit trail. ReactorVault is a **vault** layer — complementary, not
competing. This document maps our enforced mechanisms onto the ERC-8196
policy vocabulary to show the design covers the same ground.

**This is a vocabulary alignment, not a compliance claim.** ReactorVault does
not implement `IAIAgentAuthenticatedWallet` and does not depend on the
ERC-8126 registry; the mapping is at the level of guarantees, not interfaces.

| ERC-8196 policy field | ReactorVault mechanism (enforced in code) |
|---|---|
| `maxValuePerTx` | The entry is amount-scoped: an agent (or anyone holding the client key) can pull at most the exact USDC amount the client's permit signature names — and the service charge is hard-capped at $1 and 2% of the contribution (EntryBase) |
| `validAfter` / `validUntil` | Every entry permit carries its own deadline (EIP-2612): the authorization expires with the signature |
| `allowedActions` | The client surface is exactly two actions — `enter` and `withdrawAll`; everything else is owner-only or internal |
| `allowedContracts` / `blockedContracts` | The executor accepts orders only from the brain (single-sender allowlist); vault funds move only through the vault's own bounded paths (adapters are plugins with strict settlement) |
| immutable audit trail | Every state change emits an event with a stable topic0 (see `deployments.json`): `EntryOrdered → EntryPlanned → SeatCompleted → GuardFired / GuardActed → Withdrawn` — a per-client causal chain on public chains |
| user sovereignty ("final say") | `withdrawAll` is always available, only the owner's key can call it, and nothing in the system can block it |

The honest wallet-layer gap: session-scoped delegation **without key sharing**
(ERC-8196's core) is not offered yet — an agent operating a client today does
so with the client's own key. Session keys and policy-bound delegation are on
the roadmap (see the README's status section).
