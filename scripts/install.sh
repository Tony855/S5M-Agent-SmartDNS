#!/usr/bin/env bash
set -Eeuo pipefail

cat >&2 <<'MESSAGE'
[deprecated] S5M-Server controller installation is no longer provided by
Tony855/S5M-Agent-SmartDNS.

Use the canonical Master repository instead:
  sudo git clone https://github.com/Tony855/S5M-Master.git /root/S5M-Master
  sudo env S5M_INSTALL_REF=<verified-tag-or-full-commit-sha> bash /root/S5M-Master/scripts/install.sh

This repository is for Agent node deployment and Agent images only.
MESSAGE
exit 2
