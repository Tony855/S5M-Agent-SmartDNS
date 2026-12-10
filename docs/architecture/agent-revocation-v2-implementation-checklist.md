# Agent-side implementation checklist: revocation protocol v2

This file is an Agent implementation checklist, not a second protocol specification.

The normative wire contract, transaction invariants, durable Fence semantics, isolation requirements and paired acceptance matrix are maintained in the Master repository:

- [Agent authorization revocation protocol v2](https://github.com/Tony855/S5M-Master/blob/main/docs/architecture/agent-authorization-revocation-v2.md)

## Agent-owned work

1. Persist the stable Agent UUID and machine code during authenticated registration. Do not infer identity from an event or mutable config.
2. Reject v2 events unless protocol version, Agent UUID, machine code, event identity, authorization revision and revoke epoch match the local state and monotonic rules.
3. Replace the v1 fence/lifecycle split with one atomic durable state record containing the active Fence and clear watermark.
4. Keep ordinary Apply/Activated ACK and recovery-ticket ACK strictly separate from Fence clearance.
5. Accept only the dedicated, one-time Master Fence-clear authorization bound to the exact active Fence tuple and successful Apply generation.
6. Make clear-authorization replay, expiry, mismatch and crash recovery fail closed.
7. Generate capability-aware isolation evidence for SmartDNS, No-SmartDNS and RouterOS. Process absence alone must never produce an isolated receipt.
8. Keep Agent runtime, image definitions and service entrypoints in this repository. Do not introduce Master control-plane handlers, migrations or admin UI here.

## Required local test groups

- Identity binding: matching identity; wrong Agent UUID; wrong machine code; changed local identity; malformed identity.
- Fence state: monotonic epochs; same-epoch conflict; revision mismatch; corruption; symlink; permission failure; atomic crash boundaries; durable clear watermark.
- Clear authorization: valid one-time use; duplicate; replay; expired; wrong event; wrong epoch; wrong revision; wrong Apply ID/generation; wrong Agent.
- Isolation: process, listener, TUN, DNS redirect, policy route, nftables/iptables and residual forwarding checks for every supported runtime variant.
- Compatibility: v1 input fails closed or follows an explicitly approved migration path; unknown protocol versions fail closed.
- Paired acceptance: exact Master/Agent SHAs and PostgreSQL 17; see the normative matrix in the Master contract.

## Merge policy

This checklist must not be merged as evidence that implementation or runtime acceptance is complete. Keep implementation PRs Draft until all paired gates pass. Do not publish images or deploy production from this change.
