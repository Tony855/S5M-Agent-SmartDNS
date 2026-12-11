# Historical audit: Controller source mirror in Agent

**Status: superseded; retained as historical migration evidence.**

This document records the earlier discovery that the Agent repository contained a copy of the Controller under `server/`. It is retained only as historical migration evidence; it is not an implementation plan.

## Current ownership boundary

- `Tony855/S5M-Master/server/` is the canonical Controller source, including its PostgreSQL schema, migrations, web UI, installer and service runtime.
- `Tony855/S5M-Agent-SmartDNS/s5m-agent/` is the canonical Agent execution runtime.
- `Tony855/S5M-Agent-SmartDNS/server/` is legacy duplicated Controller source and must not receive new features, migrations, UI changes, deployment logic or tests.
- The repositories coordinate through the versioned HTTP/WebSocket protocol and compatibility test vectors only. Do not copy Controller business code or database migrations into Agent.

## Cleanup order

1. Remove Agent CI jobs and path triggers that compile or test the Controller mirror.
2. Remove Agent-side Controller-only tests, docs and deployment examples.
3. Confirm Agent workflows build/test only `s5m-agent/` and its runtime assets.
4. Completed in this cleanup branch: remove the legacy Agent `server/` tree after eliminating workflow, test and documentation dependencies.
5. Keep protocol compatibility coverage using fixtures or the published protocol contract, not a second Controller source tree.

No operation in this cleanup targets the separate `Tony855/S5M-Server` repository. The Controller files discussed here are only the legacy `server/` directory inside this Agent repository.

