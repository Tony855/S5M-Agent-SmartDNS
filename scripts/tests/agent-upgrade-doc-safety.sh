#!/usr/bin/env bash
set -euo pipefail

python3 - <<'PY'
from pathlib import Path
import subprocess

doc = Path("docs/DEPLOYMENT_GUIDE_CN.md").read_text(encoding="utf-8")
section = doc.split("## 8. 升级与回滚", 1)[1].split("## 9. 故障排查", 1)[0]
required = [
    "scripts/deploy-agent.sh",
    "NEW_IMAGE_REF=",
    "docker image inspect --format '{{.Id}}'",
    'BACKUP="s5m-agent.rollback.',
    'docker rename "$NAME" "$BACKUP"',
    'docker rename "$BACKUP" "$NAME"',
    "docker start \"$NAME\"",
    "--cap-add NET_ADMIN",
    "--device /dev/net/tun:/dev/net/tun",
    "127.0.0.1:80:80/tcp",
    "/api/machine-id",
    "OLD_STAGED",
    "NEW_ATTEMPTED",
    "if (( NEW_ATTEMPTED )); then",
]
for value in required:
    assert value in section, f"missing safe-upgrade safeguard: {value}"

assert "--init \\" not in section, "manual upgrade must not override s6-overlay PID 1"
block = section.split("sudo bash <<'BASH'", 1)[1].split("\nBASH", 1)[0]
assert "sudo docker " not in block, "root-run upgrade block must not require nested sudo"
subprocess.run(["bash", "-n"], input=block, text=True, check=True)
assert "docker rm s5m-agent" not in section, "manual upgrade must not delete the old container before validation"
assert "docker stop s5m-agent\ndocker rm" not in section, "destructive stop/remove upgrade sequence remains"
print("Manual Agent upgrade and rollback documentation safeguards verified.")
PY
