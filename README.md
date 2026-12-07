# S5M Agent + SmartDNS

This repository owns the **S5M Agent node runtime**, SmartDNS/Mihomo integration, Agent container images, and node deployment tooling. It is not the canonical source for installing or upgrading the S5M-Server controller.

- **Controller (S5M-Server):** maintained and installed only from [Tony855/S5M-Master](https://github.com/Tony855/S5M-Master). Follow that repository's installation and operations runbook.
- **Agent with SmartDNS:** `ghcr.io/tony855/s5m-agent-smartdns:dev`.
- **Agent without SmartDNS:** `ghcr.io/tony855/s5m-agent-no-smartdns:dev`.
- **Architectures:** Linux AMD64 and ARM64 for both Agent image variants.
- **SmartDNS listener (SmartDNS image only):** container loopback `127.0.0.1:6053` (UDP/TCP).
- **Persistent Agent data:** `/data` in the container; host data is managed by the deployment configuration.

Controller and Agent protocol compatibility is governed by the API contract and compatible release versions. Do not install the controller from this repository or mix controller database/environment paths with Agent node data.

## Build

```sh
docker build --platform linux/amd64 --build-arg SMARTDNS_COMMIT=21c940edc65520849ba03544c5cf8d9cf326e680 -f s5m-agent/Dockerfile.smartdns -t s5m-agent-smartdns:local .
```

See [SmartDNS guide](s5m-agent/smartdns/README.md), [文档索引](docs/README.md), [Agent 部署运行手册](docs/INSTALL_DEPLOY_RUNBOOK_CN.md), [Agent 部署入口](docs/DEPLOYMENT_GUIDE_CN.md), and [Agent API contract](docs/AGENT_API_CONTRACT.md).

## Compose image references

Compose examples accept explicit image overrides: `S5M_AGENT_IMAGE`, `SMARTDNS_IMAGE`, and `MIHOMO_IMAGE`. Set them in a local, uncommitted `.env` file to a verified release tag or content-addressed reference such as `ghcr.io/tony855/s5m-agent-smartdns@sha256:<multi-arch-index-digest>`. For production, pin the multi-architecture index digest, verify image platforms with `docker buildx imagetools inspect`, and retain the previous reference for rollback. See [deployment guidance](docs/AGENT-DEPLOYMENT.md#compose-镜像版本固定与覆盖).
