# Agent Apply Protocol v2

This document defines the wire contract shared by S5M-Master and S5M-Agent-SmartDNS. It is a protocol contract, not a claim that both implementations are complete.

## Identity and target binding

- The authenticated WebSocket credential resolves to exactly one stable Agent identity (agent_id); machine_code remains a compatibility/display key, not an operator-selectable Apply target.
- A policy draft belongs to one Agent identity.
- An Apply transaction is created for one Agent identity and one immutable payload snapshot.
- The Agent identity in the authenticated session is authoritative. A payload cannot nominate a different target.
- Batch Apply creates one independent transaction, generation, request ID, and digest set per Agent. No snapshot is reused across Agents.

## Master to Agent: config.sync

Required fields:

| Field | Type | Meaning |
|---|---|---|
| type | string | config.sync |
| id | string | Unique request/transaction ID |
| config_generation | uint64 | Strictly increasing generation for this Agent |
| sha256 | lowercase hex SHA-256 | Digest of exact Mihomo YAML bytes |
| yaml | string | Exact Mihomo YAML bytes represented as UTF-8 |

Optional SmartDNS fields are an atomic pair: smartdns_sha256 and smartdns_yaml. They must both be present or both absent. Per-client ingress contract, when required, is bound to the same transaction and digest set.

Reject empty IDs, zero generations, malformed digests, missing payloads, partial SmartDNS pairs, oversized payloads, unknown schema versions, and any payload whose digest does not match its exact bytes.

## Agent durable transaction

Before mutating runtime files, Agent must persist:
- schema version and image capability;
- highest seen generation;
- pending generation and request ID;
- pending Mihomo and optional SmartDNS digests;
- source runtime mode and transaction phase.

Generation must be strictly greater than the persisted highest generation. Failed or interrupted generations are never reused.

The Agent then validates and applies the complete transaction atomically, runs capability-specific readiness probes, and records local Applied state. Applied means the local transaction committed; it does not mean Master acknowledged it or the policy is activated.

## Agent to Master: config.ack

Required fields:

| Field | Type | Meaning |
|---|---|---|
| type | string | config.ack |
| id | string | Exact transaction ID |
| config_generation | uint64 | Exact generation received |
| apply_state | enum | applied, failed, or unchanged |
| applied_sha256 | string | Actual local Mihomo digest, empty on failure when unavailable |
| smartdns_applied_sha256 | string | Actual local SmartDNS digest or empty |
| rollback_state | enum | Explicit transaction rollback outcome |
| message | string | Bounded, sanitized diagnostic |

Master must authenticate the socket identity, match the exact pending transaction, generation, request ID, and digest set, and persist the ACK transactionally. Duplicate ACKs are idempotent only when every immutable result field matches. Conflicting ACKs are rejected and audited. A stale, future, replayed, or cross-Agent ACK is rejected.

## Master response: config.acknowledged

Master responds only after durable persistence:

- type: config.acknowledged
- id: exact request ID
- config_generation: exact generation
- ok: boolean
- message: bounded diagnostic

Agent must persist the acknowledgement before attempting activation. Missing or invalid response leaves the transaction pending and must be recoverable on reconnect; it must not silently mark the policy Managed.

## Agent to Master: config.activated

After the Agent has durably activated the acknowledged generation as Managed and all runtime readiness gates still pass, it sends a second receipt:

| Field | Type | Meaning |
|---|---|---|
| type | string | config.activated |
| id | string | Exact request ID of the acknowledged Apply |
| config_generation | uint64 | Exact activated generation |
| applied_sha256 | lowercase hex SHA-256 | Exact active Mihomo digest |
| smartdns_applied_sha256 | lowercase hex SHA-256 or empty | Exact active SmartDNS digest, or empty when absent |

The receipt is sent only after local activation is durably recorded. It is not a substitute for config.ack and cannot advance a pending or failed Apply. The controller authenticates the WebSocket identity and checks the request ID, generation, both digests, and prior acknowledged state. Exact duplicate receipts are idempotent; stale, replayed, cross-Agent, wrong-digest, and out-of-order receipts are rejected.

## Master response: config.activated.acknowledged

The controller responds only after persisting the activation receipt:

- type: config.activated.acknowledged
- id: exact request ID
- config_generation: exact generation
- ok: boolean

The Agent clears its durable activation-receipt retry latch only after validating this exact response. If the response is lost, the Agent must retry the same receipt after reconnect before requesting a newer configuration generation. Receipt acknowledgement must never unlock a Locked runtime.

## Activation and recovery

- Applied: local transaction and readiness probes succeeded.
- Acknowledged: Master durably recorded the exact Applied result.
- Activated: Agent persisted the acknowledged generation as the active Managed policy after all capability-specific gates passed.
- Managed is permitted only when Applied = Acknowledged = Activated for the same generation and the active digest equals the verified last-known-good digest.
- Every failed Apply, including a first activation, is terminal and enters Locked. It never returns to Bootstrap Direct and never restores a last-known-good configuration or generation.
- Preserve candidate/partial state and diagnostics; keep the control plane available while user traffic remains fail-closed.
- Operator correction is a new, higher generation and a new transaction. It is not a rollback or generation rewind.

## Required integration tests

1. Valid first Bootstrap-to-Managed apply.
2. Valid Managed-to-new-Managed apply.
3. Applied ACK followed by Master persistence failure.
4. Duplicate identical ACK and conflicting duplicate ACK.
5. Wrong Agent identity, request ID, generation, or digest.
6. Generation replay and downgrade.
7. Disconnect before apply, after apply, after ACK send, and after Master persistence.
8. Restart after process loss at each transaction boundary; verify the exact failed generation is recorded and the candidate is never reapplied.
9. Candidate/partial state remains diagnosable; no LKG snapshot or older generation is restored.
10. SmartDNS, No-SmartDNS, RouterOS AMD64 and ARM64 capability-specific gates.

11. Activation receipt lost after local activation; reconnect retries the same request ID, generation and digest pair.
12. Locked runtime can retry a historical activation receipt without becoming Managed or being unlocked.

No implementation is considered complete until both repositories implement this contract and these tests run against the final paired commits.


## Terminal failed Apply receipt and reconnect behavior

The Agent must durably record a terminal failed Apply receipt before sending `config.ack`. The receipt binds the exact generation, request ID, policy digest, SmartDNS digest, applied digests, failure disposition and bounded diagnostic message.

- Persist the receipt in the lifecycle state and transition the runtime to `Locked` before attempting the failed ACK.
- Retain the original request ID across WebSocket reconnects. Do not generate a new request ID for a recorded failed generation.
- If Master redelivers the exact `config.sync` snapshot, resend the stored failed ACK without executing the candidate again.
- If Master returns `config.failed`, verify the returned generation, request ID, digests and disposition against the durable receipt. Clear only the receipt retry latch; keep the runtime `Locked`.
- A mismatched generation, request ID, digest or disposition is rejected. A different generation cannot be applied while the runtime is `Locked`.
- Duplicate terminal confirmations are idempotent. The durable failure identity remains available for subsequent reconnects.

The Master protocol accepts `rollback_state=not_attempted` for every failed Apply under the fail-stop contract. Existing terminal records using legacy `succeeded` or `failed` dispositions are replayed exactly as persisted; the Agent must never reinterpret an old receipt or reapply its candidate.

