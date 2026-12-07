# Agent / Master server source migration audit

Audit date: 2026-12-07

## Current tree comparison

The audit compares Git blob IDs for every tracked file below `server/` on both default branches.

| Metric | Master | Agent |
|---|---:|---:|
| Total files | 93 | 92 |
| Paths present in both | 83 | 83 |
| Identical blobs among common paths | 54 | 54 |
| Divergent blobs among common paths | 29 | 29 |
| Master-only paths | 10 | — |
| Agent-only paths | — | 9 |

A direct directory copy is unsafe. In particular, `server/internal/app/handlers.go`,
`store.go`, `agent_websocket.go`, `configgen.go`, and the migration history
have material behavior differences.

## Classification

### Product identity / deployment isolation — retain repository-specific values

- `server/internal/app/config.go`: distinct default backup directories.
- `server/internal/app/store.go`: distinct database product identities and schema behavior.
- `server/migrations/00001_initial_schema.sql`: product identity constraints differ.
- `server/postgres/**`, Docker and environment files: deployment-specific identity and credentials must not cross repositories.
- `server/postgres_backup.go`: backup artifact naming is product-specific.

These are not candidates for blind synchronization.

### Agent-only SmartDNS/Mihomo implementation — retain in Agent until extracted

- `server/cmd/dns-plan-extractor/**`
- `server/internal/app/mihomo_dns_upstream_extract.go` and tests
- `server/internal/app/mihomo_egress_extract.go` and tests
- `server/internal/app/mihomo_graph.go` and tests

These files implement Agent-side DNS/Mihomo configuration extraction and graph behavior. They are not safe to delete merely because they do not exist in Master.

### Master-only newer transaction / apply work — review for a deliberate backport

- `server/internal/app/agent_apply_transaction_test.go`
- `server/internal/app/agent_apply_websocket_test.go`
- `server/internal/app/smartdns_config_*_fixture_test.go`
- `server/internal/app/smartdns_config_ipv6_ingress_test.go`
- `server/migrations/00002_agent_apply_transactions.sql`
- `server/migrations/00003_remove_global_config.sql`
- `server/migrations/00004_agent_apply_activation_receipts.sql`

The migration sequence cannot be copied into Agent as-is: Agent already has its own
`00002_remove_global_config.sql`. Schema versions and upgrade paths must be reconciled
with explicit forward-only migrations and upgrade tests.

### Shared paths with divergent behavior — require semantic merge, not blob replacement

The 29 divergent paths are:

- `server/.env.example`, `server/DOCKER_DEPLOY.md`, `server/Dockerfile`,
  `server/POSTGRESQL.md`, `server/docker-compose.yml`
- `server/internal/app/agent_runtime_capabilities.go`,
  `agent_runtime_capabilities_test.go`, `agent_status.go`, `agent_status_test.go`,
  `agent_websocket.go`, `agent_websocket_test.go`, `config.go`, `configgen.go`,
  `configgen_test.go`, `handlers.go`, `handlers_test.go`, `postgres_backup.go`,
  `postgres_db_test.go`, `smartdns_config_test.go`, `smartdns_default_routing_test.go`,
  `smartdns_mihomo_test.go`, `store.go`, `store_test.go`, `template.go`,
  `template_rollback_test.go`, `template_test.go`
- `server/migrations/00001_initial_schema.sql`
- `server/web/app.js`, `server/web/index.html`

The largest semantic divergences are in the WebSocket protocol, configuration generation,
handler/store policy, and template lifecycle. These require API/schema contracts and
cross-product tests before extraction or replacement.

## Current source publication boundary

- `Tony855/S5M-Master/server/` is the canonical source for the Master controller.
- Agent's duplicate mutable `source.zip` importer has been removed.
- Master publishes versioned source only from an explicit `s5m-server-v*` tag and records
  the exact commit, server tree, and archive SHA-256 in its release manifest.
- No Agent consumer is enabled until a real immutable release exists and the Agent-specific
  files and divergent behavior have a documented extraction boundary.
- Do not create a floating `main` consumer, do not replace Agent's `server/` from a tarball,
  and do not remove the compatibility mirror while Agent workflows still build/test it.

## Required completion gates

1. Extract Agent-specific SmartDNS/Mihomo modules behind a documented package/API boundary.
2. Reconcile WebSocket, config generation, handlers, store, templates, and migrations with tests.
3. Create and test an immutable Master source release; pin the full commit SHA, server tree SHA,
   and archive SHA-256 in Agent.
4. Verify fresh install and upgrade paths against both current and previous schema states.
5. Only then remove the Agent compatibility mirror and its build/test dependencies.

This audit is intentionally a migration gate, not a claim that the 29 divergent files have
already been reconciled.

## Follow-up protocol and migration evidence (2026-12-07)

A focused comparison of the current `agent_websocket.go` implementations confirms that the WebSocket divergence is behavioral, not formatting-only:

- Agent routes `config.ack` to `ackAgentWSConfig`; Master routes the same message type to `ackAgentWSApply`, the transactional Apply acknowledgement path.
- Both Agent and Master expose the `command.request` dispatch branch and `command.ack` message type. This is not a confirmed divergence and must not be treated as a migration gap.
- Both retain `config.activated`, but that shared message name does not make the surrounding state machines interchangeable.

Therefore, do not copy either WebSocket file over the other. Before merging these protocols, define an explicit protocol/capability version, document the state transitions for config request → apply → acknowledgement → activation, and add cross-version fixtures that prove old Agent binaries cannot falsely acknowledge a Master transaction (and vice versa). Command request/ack compatibility must be handled as a separate capability, not inferred from the presence of a shared WebSocket connection.

The migration-number collision is also concrete: Agent `00002_remove_global_config.sql` and Master `00002_agent_apply_transactions.sql` have different meanings. Never copy/rename a migration into an already-used version. Any Agent backport of Master Apply transactions must use a new Agent migration number after reviewing the Agent's actual deployed schema states, with forward-only upgrade tests from both the pre-removal and post-removal Agent schemas.

### Next executable reconciliation sequence

1. Inventory every WebSocket message type and its producer/consumer on both sides; record required capability gates.
2. Define a versioned transaction acknowledgement contract and golden JSON fixtures before code changes.
3. Build a schema mapping from Agent's existing migration ledger to Master transaction tables; add a new forward-only Agent migration only after the mapping is reviewed.
4. Run mixed-version integration tests (old Agent/new Master and new Agent/old Master) and verify that unsupported transaction messages fail closed.

A second focused symbol inventory confirms additional behavior that must be preserved during semantic reconciliation:

- Master `store.go` contains durable Apply transaction operations (`EnsureAgentIdentity`, `PrepareAgentApplySnapshot`, `AckAgentApply`, `ActivateAgentApply`, pending/latest snapshot queries, and request-ID lookup) that are absent from Agent's mirror. These are not safe to transplant as isolated functions; they depend on Master schema, transaction invariants, and the WebSocket Apply acknowledgement state machine.
- Agent `template.go` contains `validateMihomoTemplateSecurity`, `isEncryptedMihomoDNSEndpoint`, and `isLiteralEncryptedBootstrapDNSEndpoint`, which are absent from Master. These Agent security checks must remain effective if template code is reconciled; a Master-side replacement must not silently drop encrypted-DNS endpoint validation.
- Agent `handlers.go` has the additional `remoteAgentMihomoHealthy` helper. Its caller and health semantics need explicit ownership review before removal.

This makes the next code-level unit of work clear: reconcile the Master Apply transaction store as one schema + store + WebSocket state-machine change, while independently preserving Agent template security validation and remote Mihomo health behavior. Do not split transaction persistence from its protocol and migration prerequisites.



### Correction to WebSocket dispatch comparison (2026-12-07)

A subsequent direct comparison of both current `agent_websocket.go` files confirmed that `command.request` is dispatched in both repositories through `sendAgentWSCommand`. The earlier statement that Master lacked this branch was incorrect and is superseded by this correction. The confirmed semantic difference remains the `config.ack` routing/handler contract; the full producer/consumer state machine still requires a message-by-message trace and mixed-version tests before migration.
