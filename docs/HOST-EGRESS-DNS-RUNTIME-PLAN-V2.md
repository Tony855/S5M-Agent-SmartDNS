# DNS Runtime Plan v2 — design contract

Status: proposed design, not an implemented or accepted runtime format.

This document records the cross-layer contract required before changing the host-egress plan schema. The current `scripts/host-egress/plan.py` accepts schema version 1 only. Do not emit v2 documents until the Go extractor, plan generator, evidence verifier, nftables compiler, installer and Agent readiness consumer have been updated together.

## Why a version is required

The Go Mihomo inventory already distinguishes routed DNS upstreams, direct DNS upstreams, bootstrap DoT endpoints and the system-resolver fallback. The current Python plan has only `controller`, `bootstrap`, `proxy_endpoints` and `data_sources`. Folding DNS endpoints into proxy endpoints loses the distinction between DNS application traffic and a proxy node's outer transport. A port-only firewall rule also cannot prove that a DNS request used the intended proxy path.

## Required v2 top-level model

Keep the existing generation, expiry and configuration binding fields. Add a required `dns_upstreams` collection. Every entry must be typed and carry:

- stable source path from the normalized Mihomo config;
- role: `bootstrap`, `routed-upstream`, or `direct-upstream`;
- protocol: `udp`, `tcp`, `dot`, `doh`, `doq`, or `doh3`;
- canonical host and port; hostname entries must be resolved only by the signed evidence flow;
- routing intent: `rules`, `proxy`, or `direct`;
- optional proxy-group reference when routing intent is `proxy`;
- resolved IPv4/IPv6 addresses and bounded TTL only after evidence verification.

Do not infer a destination IP from a proxy group name, an interface binding, a hostname, or a URL fragment. Do not silently convert an unknown transport to TCP.

## Semantics that must remain distinct

| Mihomo configuration intent | Plan meaning | Firewall consequence |
|---|---|---|
| `nameserver` / `fallback` with `#RULES` | routed-upstream, routing=`rules` | Must follow the actual Mihomo rule path; never create a direct DNS allowlist entry |
| `#proxy` or a named proxy group | routed-upstream, routing=`proxy`, preserve group identity | Allow only the outer proxy endpoint separately; do not allow the DNS resolver destination directly |
| `direct-nameserver` | direct-upstream, routing=`direct` | Explicit direct exception only after signed hostname resolution and policy approval |
| `default-nameserver` / `proxy-server-nameserver` | bootstrap, protocol preserved | Narrow literal/resolved bootstrap exception; disclose that resolver sees bootstrap metadata |
| `dns.enable: false` | explicit system-resolver mode / unresolved path | Must not become an empty successful plan or implicit allow; readiness remains false unless separately constrained |

The official `#h3=true` marker must produce protocol `doh3` (QUIC/UDP semantics), not generic HTTPS/TCP. DoQ remains distinct from DoT. A URL scheme alone does not prove the packet followed the intended proxy.

## Validation and fail-closed rules

1. Reject unknown schema versions, fields, roles, protocols, routing intents and proxy-group references.
2. Reject `direct` routing unless an explicit policy section authorizes that exact source and endpoint.
3. Reject `rules` and `proxy` entries that are translated into direct destination allowlist rules.
4. Reject hostname endpoints without fresh signed evidence bound to config SHA, generation, expiry and source path.
5. Reject stale, duplicate, special-purpose, malformed or family-mismatched resolved addresses.
6. Preserve IPv4 and IPv6 as independent address-family evidence; an IPv4 answer cannot authorize IPv6 egress or vice versa.
7. Reject ambiguous `system`, DHCP and interface aliases as exact remote endpoints; retain them as unresolved modes requiring explicit readiness policy.
8. Keep proxy-node outer transport endpoints separate from DNS resolver endpoints.
9. Do not globally block UDP/443: Hysteria/TUIC and DoQ/HTTP3 have different ownership and routing requirements. Policy must be endpoint- and intent-aware.
10. A syntactically valid plan is not proof that packets used the requested path. Readiness requires fresh host enforcement attestation and runtime probes.

## Cross-layer migration order

The v2 change is not complete until all stages agree on the same canonical object:

1. Go extractor emits typed DNS candidates, including role, protocol, routing intent and source path.
2. Server serialization preserves those fields without lossy conversion.
3. Python plan generator maps only explicit candidates; it does not resolve DNS itself.
4. Signed evidence binds resolution to config SHA, plan generation, source path, protocol, address family and expiry.
5. Plan validator rejects unknown/ambiguous semantics and verifies all cross-references.
6. nftables compiler consumes only explicitly authorized direct/bootstrap endpoints; routed DNS is enforced through the selected proxy path, not resolver-IP direct exceptions.
7. Host controller read-back and attestation bind the applied policy to container ID, network ID, start time, IPs, config SHA and plan generation.
8. Agent readiness consumes that attestation and fails closed on missing, stale or mismatched proof.

## Compatibility and rollout

- Keep schema v1 parsing unchanged while v2 is developed behind explicit tests.
- Do not silently upgrade v1 documents or infer missing v2 fields.
- During transition, v1 may continue to represent the existing narrow DNS-port guard, but it must not claim full DNS egress isolation.
- Do not install, deploy or publish images as part of schema migration.
- Remove v1 only after all producers and consumers have moved and CI covers both upgrade and rollback paths.

## Acceptance tests required before implementation is considered complete

- Golden Go-to-Python fixtures for UDP/TCP DNS, DoT, DoH, DoQ, DoH3, `#RULES`, named proxy group, direct-nameserver, bootstrap and system resolver.
- Negative tests proving routed DNS never becomes direct resolver-IP allowlist entries.
- IPv4 and IPv6 evidence expiry, replay, wrong-config-SHA and wrong-generation rejection.
- Proxy group rename/removal and proxy endpoint rotation.
- nftables compile and exact read-back tests for both address families.
- Readiness false for missing, stale, revoked or identity-mismatched attestation.
- Explicit tests proving Hysteria/TUIC UDP/443 is not broken by DNS policy.
- Isolated dual-stack packet capture before any claim of leak prevention.

## Current verification boundary

This is an architecture contract only. No v2 runtime schema, firewall behavior, production configuration, or packet-capture result is implemented by adding this document. Real host, Docker and RouterOS acceptance remains deferred where no isolated environment is available.
