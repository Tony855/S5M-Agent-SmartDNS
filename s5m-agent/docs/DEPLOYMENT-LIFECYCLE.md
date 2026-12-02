# S5M Agent Docker deployment lifecycle

This document describes the managed lifecycle in `scripts/deploy-s5m-agent.sh`. It applies to the repository-managed Docker deployment path; it does not change the host ingress controller's independent readiness contract.

## Normal replacement

1. Validate the data path, ingress options, port conflicts and host prerequisites.
2. Pull and verify the candidate image while the current Agent is still running.
3. Resolve the candidate to an immutable local image ID.
4. Stop and rename the current container to a unique rollback name.
5. Start the candidate with the existing persistent data directory.
6. Verify container health and port-publication restrictions.
7. Provision the routed Docker ingress and let the host controller generate fresh readiness evidence.
8. Remove the rollback container only after both candidate health and ingress provisioning succeed.

## Explicit full reset

An explicit `WIPE_DATA=true` operation first creates a root-owned mode-0600 data archive and validates its ownership, permissions and contents, then stops and renames the old container. Python 3 is required before the old container is stopped when an existing data directory must be archived. Before root extraction, the validator rejects absolute/traversal/duplicate paths, symbolic links, hard links, special files, and setuid/setgid/sticky mode bits; extraction does not restore archive ownership. The old container and archive are retained while the new data directory and candidate container are prepared.

If candidate creation, health validation, or routed ingress provisioning fails:

1. Remove the candidate container.
2. Validate the archive entries remain under the expected data-directory prefix.
3. Restore the pre-reset data directory.
4. Only after the restored directory is verified, rename the rollback container back and start it.
5. Keep the archive as a recovery artifact.

If archive validation or extraction fails, **do not start the old container**. Keep its rollback copy stopped and preserve the archive for manual recovery. A missing rollback container is an error, not a successful rollback.

## Readiness is independent

Container health is not ingress readiness. The deployer does not set `source_ip_preserved`, `firewall_ready`, `firewall_persistent`, `udp_ready`, or `tcp_ready`. Those values must come from the host controller's verified physical capture/HMAC, live routed Docker network, exact nftables state, active host timer and Agent-side interface/socket observations.

No step in this lifecycle opens public DNS. Host publication remains loopback-only; source-CIDR firewall rules and the Master ingress readiness gate remain mandatory. Docker source-IP experiments are CI evidence only and do not replace physical LAN/router IPv4/IPv6 UDP/TCP, real proxy CONNECT/DoT or external egress-IP field acceptance.
