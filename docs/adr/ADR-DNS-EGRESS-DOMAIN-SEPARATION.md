# ADR: Separate DNS Egress Policy from Business Proxy Routing

- Status: Proposed architecture; implementation and packet-level acceptance are not complete.
- Date: 2026-12-08
- Scope: Linux Agent with/without SmartDNS, SmartDNS shared and per-client modes, and RouterOS as a separate platform contract.

## Context

The Agent has two distinct policy domains:

1. Business traffic routing: `global`, `rule`, `split`, `return`, and `game`.
2. DNS transport routing: bootstrap resolvers, Mihomo-owned DoH/DoT, SmartDNS upstreams, and per-client DNS upstreams.

They must not inherit each other's fallback behavior implicitly. In particular, a business mode that intentionally permits `DIRECT` must not silently make a DNS upstream direct. Conversely, a DNS resolver failure must not rewrite or weaken the business routing policy.

The current shared SmartDNS implementation uses a process rule such as `PROCESS-NAME,smartdns,SMARTDNS-PROXY`. That can constrain the egress of the SmartDNS process as a whole, but it cannot distinguish the 6053 and 6054 listeners by the origin of an outbound socket. Therefore it cannot, by itself, prove that international and domestic listeners use different proxy exits.

## Decision

Treat DNS egress as a separately modeled and separately validated policy domain.

- Keep the existing business routing mode as an independent input; do not infer DNS egress from the terminal business `MATCH` rule.
- Require an explicit DNS egress strategy for each supported SmartDNS mode. An omitted strategy must resolve to a documented safe default, never to implicit direct routing.
- Keep bootstrap resolution as a separate, narrowly scoped capability with explicit resolver IPs, TLS identity, permitted query scope, and host egress authorization.
- In shared mode, document the process-level rule as a single shared egress policy only. Do not claim independent 6053/6054 exits until the runtime can distinguish those socket classes.
- In per-client mode, preserve the client-to-listener-to-SmartDNS-group mapping as one authoritative mapping. Do not report per-client isolation as ready merely because a Mihomo listener was generated.
- Keep no-SmartDNS mode independent of ports 6053/6054 and make its resolver policy explicit.
- Treat RouterOS as a separate enforcement target. Linux TUN, cgroup, namespace, and nftables assumptions do not establish RouterOS behavior.

## Candidate enforcement mechanisms to evaluate

The implementation phase must compare, rather than prematurely assume, one of these mechanisms:

1. Separate SmartDNS instances with distinct process identities and explicit upstream ownership.
2. Separate network namespaces or equivalent host-enforced egress domains for DNS upstream classes.
3. A supported per-upstream proxy transport that can be proven by runtime socket and packet evidence.

A mechanism is acceptable only if it can distinguish the required DNS classes at the point where outbound sockets are created, survives restart/reconfiguration, and fails closed when its enforcement component is unavailable. A Mihomo process-name rule alone does not meet the per-listener distinction requirement.

## Required configuration model

The typed DNS policy should identify at least:

- resolver class: bootstrap, international, domestic, or per-client;
- upstream endpoint: literal address, port, transport, TLS server name, and certificate identity requirements;
- egress mode: explicitly authorized proxy group or explicitly authorized bootstrap path;
- owner: shared service instance or stable client mapping ID;
- lifecycle state: desired, applied, verified, and last-known-good revision;
- evidence: config digest, validator version, endpoint identity, and runtime observation.

Unknown fields, duplicate IDs, ambiguous ownership, unresolved proxy references, and an implicit `DIRECT` fallback must be rejected.

## Required mode matrix

Before implementation is accepted, test every business mode against each DNS mode. The matrix must prove that business routing changes do not change DNS egress unless an explicit DNS policy revision changes.

| Business mode | No SmartDNS | SmartDNS shared | SmartDNS per-client |
|---|---|---|---|
| global | Independent DNS policy; no implicit direct | Explicit shared proxy group; no DIRECT member | Each client mapping bound to its assigned egress |
| rule | DNS does not inherit business catch-all | Explicit shared proxy group; no catch-all inheritance | Each client mapping bound to its assigned egress |
| split | Legacy business DIRECT behavior does not authorize DNS DIRECT | Explicit shared proxy group | Each client mapping bound to its assigned egress |
| return | CN/overseas business rules do not implicitly select DNS egress | Explicit DNS policy; no process-rule ambiguity | Each client mapping bound to its assigned egress |
| game | Business DIRECT behavior does not authorize DNS DIRECT | Explicit shared proxy group | Each client mapping bound to its assigned egress |

RouterOS requires a separate matrix covering its native resolver, IPv4/IPv6, routing table, container firewall, and rollback behavior.

## Validation gates

### Static configuration

- Parse all default templates and generated configurations with duplicate-key rejection.
- Validate resolver endpoints, transport, literal bootstrap IPs, TLS identity, and port ownership.
- Validate every proxy/group reference and reject DNS groups that can reach `DIRECT`.
- Assert no-SmartDNS output contains no 6053/6054 reference or SmartDNS process route.
- Assert SmartDNS shared output contains exactly one authoritative route and no hidden business-rule shadowing.
- Assert per-client listener, client CIDR, SmartDNS group, and upstream ownership form a bijection with no collisions.
- Validate config transitions: enabled, disabled, missing ACK, stale ACK, unhealthy daemon, and rollback.

### Runtime and negative tests

- Verify DNS answer path separately from DNS upstream socket egress.
- Exercise IPv4-only, IPv6-only, and dual-stack upstream reachability; an unreachable address family must not cause an unauthorized direct fallback.
- Inject missing proxy, unhealthy proxy group, missing SmartDNS binding, stale ingress proof, Mihomo restart, SmartDNS restart, and lost ACK.
- Capture packets at container and host interfaces. Test UDP/TCP 53, UDP/TCP 853, and unauthorized DoH destinations over TCP/443.
- Prove that when TUN/Mihomo enforcement is stopped, the container cannot silently use the Docker bridge's default route for DNS.
- Repeat platform-specific enforcement tests on RouterOS 7.x; Linux results are not transferable.

### Apply and rollback

- Apply only a fully validated immutable config revision.
- ACK must identify the exact config digest and enforcement revision; process-running telemetry is not an apply ACK.
- If runtime verification fails, retain the last-known-good config and restore the previous enforcement policy atomically.
- A successful plan generator, static validator, or firewall dry-run is not runtime readiness evidence.

## Explicit non-claims

Until the runtime and packet-level gates pass, the project must not claim:

- DNS zero-leak protection;
- separate domestic/international egress in shared single-process mode;
- per-client isolation based only on listener creation;
- complete DoH control based only on blocking ports 53/853;
- RouterOS parity based on Linux CI;
- production readiness based only on unit tests or container health.

## Implementation sequence

1. Introduce typed DNS egress policy and a validator independent of business routing.
2. Add the full business-mode × DNS-mode contract test matrix.
3. Select and prototype the socket-level enforcement mechanism for shared domestic/international egress.
4. Bind per-client listener generation and SmartDNS upstream generation to one stable mapping artifact.
5. Integrate host egress lifecycle, read-back, ACK, and last-known-good rollback.
6. Add Linux dual-stack packet tests and separate RouterOS 7.x acceptance.
7. Only then enable production rollout behind an explicit capability gate.
