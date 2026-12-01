#!/usr/bin/env bash
# /root/deploy-s5m-agent.sh
# 交互式管理 s5m-agent（SmartDNS + Mihomo）容器
#   用法:
#     ./deploy-s5m-agent.sh          # 进入交互菜单
#     ./deploy-s5m-agent.sh deploy   # 直接执行自动部署（兼容原脚本行为）
set -euo pipefail

CONFIG_FILE="${CONFIG_FILE:-/root/.s5m-agent.conf}"

# ================= 默认配置 =================
CONTAINER_NAME="s5m-agent"
IMAGE="ghcr.io/tony855/s5m-agent-smartdns:dev"
NO_SMARTDNS_IMAGE="ghcr.io/tony855/s5m-agent:dev"
DATA_DIR="/opt/s5m-agent/data"
TZ_VAL="Asia/Shanghai"
RESTART_POLICY="unless-stopped"
ENABLE_PER_CLIENT_INGRESS="0"
ENABLE_PER_CLIENT_INGRESS_IPV6="0"

# 端口映射（数组内成对出现：参数 值 参数 值 ...）
PORT_MAP=(
  "-p" "127.0.0.1:80:80/tcp"
  "-p" "127.0.0.1:7890:7890/tcp"
  "-p" "127.0.0.1:7890:7890/udp"
)

# TUN 设备映射：宿主机 /dev/net/tun → 容器 /dev/net/tun
# 缺了它，Mihomo 会报 "configure tun interface: no such file or directory"
DEVICE_MAP=(
  "--device" "/dev/net/tun:/dev/net/tun"
)

# 容器 Capability：
#   NET_ADMIN —— 创建/管理 TUN 接口、修改路由（必需）
#   NET_RAW   —— 部分底层网络操作（建议，兼容 sniffer 等场景）
CAP_ADD=(
  "--cap-add" "NET_ADMIN"
  "--cap-add" "NET_RAW"
)

# 额外环境变量（成对: -e KEY=VALUE）
EXTRA_ENVS=()

# Root 会执行配置文件中的 Bash 代码；仅加载 root 私有、非符号链接的普通文件。
if [[ -e "${CONFIG_FILE}" || -L "${CONFIG_FILE}" ]]; then
  if [[ -L "${CONFIG_FILE}" || ! -f "${CONFIG_FILE}" ]]; then
    printf '[x] 拒绝加载非普通文件或符号链接配置：%s\n' "${CONFIG_FILE}" >&2
    exit 1
  fi
  config_uid="$(stat -c '%u' -- "${CONFIG_FILE}")" || {
    printf '[x] 无法检查配置文件所有者：%s\n' "${CONFIG_FILE}" >&2
    exit 1
  }
  config_mode="$(stat -c '%a' -- "${CONFIG_FILE}")" || {
    printf '[x] 无法检查配置文件权限：%s\n' "${CONFIG_FILE}" >&2
    exit 1
  }
  if [[ "${config_uid}" != "0" ]] || (( (8#${config_mode}) & 022 )); then
    printf '[x] 配置文件必须由 root 拥有且不得允许组或其他用户写入：%s\n' "${CONFIG_FILE}" >&2
    exit 1
  fi
  # Keep legacy root-owned readable configs compatible, then tighten before sourcing.
  chmod 0600 -- "${CONFIG_FILE}" || {
    printf '[x] 无法将配置文件权限收紧为 0600：%s\n' "${CONFIG_FILE}" >&2
    exit 1
  }
  # shellcheck disable=SC1090
  source "${CONFIG_FILE}"
fi

# 自动部署行为（仅 deploy 模式生效）
FULL_RESET="${FULL_RESET:-false}"
WIPE_DATA="${WIPE_DATA:-false}"
CLEAN_LEGACY_IMAGES="${CLEAN_LEGACY_IMAGES:-false}"
# ============================================

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }

# Resolve the pulled image reference to a content-addressed local image ID.
# The configured IMAGE remains unchanged for subsequent update/pull operations.
resolve_image_id() {
  local image_ref="$1" image_id
  image_id="$(docker image inspect --format '{{.Id}}' "$image_ref")" || {
    err "无法解析本地镜像 ID：$image_ref"
    return 1
  }
  [[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    err "Docker 返回了无效的镜像 ID：$image_id"
    return 1
  }
  printf '%s\n' "$image_id"
}


prepare_ingress_attestation_dir() {
  local path="/run/s5m-agent-ingress"
  if [[ -L "$path" || ( -e "$path" && ! -d "$path" ) ]]; then
    err "宿主机 ingress attestation 路径不安全：$path"
    return 1
  fi
  install -d -o root -g root -m 0755 -- "$path" || return 1
  [[ -d "$path" && ! -L "$path" ]] || { err "无法安全创建 ingress attestation 目录：$path"; return 1; }
}

validate_data_dir_path() {
  local path="${DATA_DIR}" current="" component
  local -a components=()
  if [[ -z "$path" || "$path" != /* || "$path" == "/" || "$path" == */ ||
        "$path" == *"//"* || "$path" == *"/./"* || "$path" == *"/." ||
        "$path" == *"/../"* || "$path" == *"/.." ]]; then
    err "拒绝不安全的数据目录路径：${path@Q}"
    return 1
  fi
  IFS='/' read -r -a components <<< "${path#/}"
  if (("${#components[@]}" < 2)); then
    err "数据目录必须是独立子目录，拒绝使用系统根目录"
    return 1
  fi
  for component in "${components[@]}"; do
    if [[ -z "$component" || "$component" == "." || "$component" == ".." ]]; then
      err "数据目录包含不安全路径组件：${path@Q}"
      return 1
    fi
    current+="/$component"
    if [[ -L "$current" ]]; then
      err "数据目录路径包含符号链接，拒绝继续：$current"
      return 1
    fi
    if [[ -e "$current" && ! -d "$current" ]]; then
      err "数据目录路径组件不是目录：$current"
      return 1
    fi
  done
}

# Destructive data removal is never the default. Interactive users must type
# the exact target path; automation must opt in and provide the same phrase.
ensure_no_data_dir_mounts() {
  local mount_targets mount_target
  if ! command -v findmnt >/dev/null 2>&1; then
    err "无法检查数据目录挂载点，拒绝递归清理"
    return 1
  fi
  mount_targets="$(findmnt -rn -o TARGET)" || {
    err "读取系统挂载表失败，拒绝递归清理"
    return 1
  }
  while IFS= read -r mount_target; do
    case "$mount_target" in
      "$DATA_DIR"|"$DATA_DIR"/*)
        err "数据目录包含挂载点，拒绝递归清理：$mount_target"
        return 1
        ;;
    esac
  done <<< "$mount_targets"
}

confirm_data_wipe() {
  validate_data_dir_path || return 1
  ensure_no_data_dir_mounts || return 1
  local expected="DELETE:${DATA_DIR}" confirmation=""
  if [[ -t 0 ]]; then
    read -r -p "警告：将永久删除数据目录 ${DATA_DIR}。输入 ${expected} 确认：" confirmation || return 1
  else
    if [[ "${ALLOW_DATA_WIPE:-false}" != "true" ]]; then
      err "非交互模式禁止删除数据；如确需清除，必须设置 ALLOW_DATA_WIPE=true"
      return 1
    fi
    confirmation="${CONFIRM_DATA_WIPE:-}"
  fi
  if [[ "${confirmation}" != "${expected}" ]]; then
    warn "数据清理确认不匹配，已取消"
    return 1
  fi
  return 0
}

# ---------- 环境检查 ----------
require_root() {
  if [[ $EUID -ne 0 ]]; then err "请用 root 运行"; exit 1; fi
  command -v docker >/dev/null 2>&1 || { err "未找到 docker，请先安装"; exit 1; }
  docker info >/dev/null 2>&1 || { err "docker 守护进程未运行"; exit 1; }
}

# ---------- 工具函数 ----------
container_exists() {
  docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "${CONTAINER_NAME}"
}

container_status() {
  if container_exists; then
    local st hl
    st=$(docker inspect "${CONTAINER_NAME}" --format '{{.State.Status}}' 2>/dev/null || echo unknown)
    hl=$(docker inspect "${CONTAINER_NAME}" \
         --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' 2>/dev/null || echo n/a)
    echo "${st} (${hl})"
  else
    echo "未创建"
  fi
}

# Render Docker option/value arrays without duplicating pair-walking logic.
display_option_values() {
  local array_name="$1" option="$2" value
  local -n values="$array_name"
  local -a output=()
  local i
  for ((i=0; i<${#values[@]}; i+=2)); do
    [[ "${values[i]}" == "$option" ]] || continue
    (( i + 1 < ${#values[@]} )) || continue
    output+=("${values[i+1]}")
  done
  printf '%s\n' "${output[*]:-（无）}"
}

ports_display() {
  local output
  output="$(display_option_values PORT_MAP -p)"
  if [[ "$ENABLE_PER_CLIENT_INGRESS" == "1" ]]; then
    [[ "$output" == "（无）" ]] && output=""
    output="${output:+$output }127.0.0.1::6055/udp 127.0.0.1::6055/tcp"
  fi
  printf '%s\n' "${output:-（无）}"
}

device_display() { display_option_values DEVICE_MAP --device; }
caps_display() { display_option_values CAP_ADD --cap-add; }

# 宿主机 TUN 设备自检（仅提示，不阻断）
check_host_tun() {
  if [[ ! -e /dev/net/tun ]]; then
    warn "宿主机未找到 /dev/net/tun（TUN 模式将不可用）"
    warn "可尝试: modprobe tun  （持久化: echo tun > /etc/modules-load.d/tun.conf）"
    return 1
  fi
  log "宿主机 /dev/net/tun 存在 ✓"
  return 0
}

# 端口占用预检（host 端口是否被其他容器占用）
check_port_conflict() {
  local spec hp owner
  for spec in "${PORT_MAP[@]+"${PORT_MAP[@]}"}"; do
    [[ "${spec}" == "-p" ]] && continue
    hp="${spec%%/*}"      # 80:80          / 127.0.0.1:7890:7890
    hp="${hp%:*}"         # 80             / 127.0.0.1:7890
    hp="${hp##*:}"        # 80             / 7890
    owner=$(docker ps --format '{{.Names}}|{{.Ports}}' | \
      awk -F'|' -v p=":${hp}->" -v me="${CONTAINER_NAME}" \
        '$1!=me && index($2,p){print $1; exit}')
    if [[ -n "${owner}" ]]; then
      err "宿主机端口 ${hp} 已被容器 ${owner} 占用"
      err "请先停止/删除 ${owner}，或修改端口映射后重试"
      return 1
    fi
  done
  return 0
}

# ---------- 配置持久化 ----------
# Serialize a named Bash array as safely shell-quoted config entries.
write_config_array() {
  local array_name="$1" value
  local -n values="$array_name"
  printf '%s=(\n' "$array_name"
  for value in "${values[@]}"; do
    printf '  %q\n' "$value"
  done
  printf ')\n'
}

# Write atomically with private permissions so a failed write never truncates
# the last known-good deployment configuration.
save_config() {
  local config_dir temp_file
  config_dir="$(dirname -- "$CONFIG_FILE")"
  [[ -d "$config_dir" ]] || { err "配置目录不存在：$config_dir"; return 1; }
  temp_file="$(mktemp "${CONFIG_FILE}.tmp.XXXXXX")" || {
    err "无法创建临时配置文件"
    return 1
  }

  if ! {
    printf '# s5m-agent 配置文件（由 deploy-s5m-agent.sh 自动生成）\n'
    printf 'CONTAINER_NAME=%q\n' "$CONTAINER_NAME"
    printf 'IMAGE=%q\n' "$IMAGE"
    printf 'DATA_DIR=%q\n' "$DATA_DIR"
    printf 'TZ_VAL=%q\n' "$TZ_VAL"
    printf 'RESTART_POLICY=%q\n' "$RESTART_POLICY"
    printf 'ENABLE_PER_CLIENT_INGRESS=%q\n' "$ENABLE_PER_CLIENT_INGRESS"
    printf 'ENABLE_PER_CLIENT_INGRESS_IPV6=%q\n' "$ENABLE_PER_CLIENT_INGRESS_IPV6"
    write_config_array PORT_MAP
    write_config_array DEVICE_MAP
    write_config_array CAP_ADD
    write_config_array EXTRA_ENVS
  } > "$temp_file"; then
    rm -f -- "$temp_file"
    err "写入临时配置失败，旧配置保持不变"
    return 1
  fi

  if ! chmod 0600 "$temp_file" || ! mv -f -- "$temp_file" "$CONFIG_FILE"; then
    rm -f -- "$temp_file"
    err "保存配置失败，旧配置保持不变"
    return 1
  fi
  log "配置已安全保存到 ${CONFIG_FILE}"
}

# ---------- 验证 ----------
validate_ingress_options() {
  [[ "$ENABLE_PER_CLIENT_INGRESS" == "0" || "$ENABLE_PER_CLIENT_INGRESS" == "1" ]] || { err "ENABLE_PER_CLIENT_INGRESS 必须是 0 或 1"; return 1; }
  [[ "$ENABLE_PER_CLIENT_INGRESS_IPV6" == "0" || "$ENABLE_PER_CLIENT_INGRESS_IPV6" == "1" ]] || { err "ENABLE_PER_CLIENT_INGRESS_IPV6 必须是 0 或 1"; return 1; }
  if [[ "$ENABLE_PER_CLIENT_INGRESS_IPV6" == "1" && "$ENABLE_PER_CLIENT_INGRESS" != "1" ]]; then
    err "ENABLE_PER_CLIENT_INGRESS_IPV6=1 需要同时启用 ENABLE_PER_CLIENT_INGRESS"
    return 1
  fi
  if [[ "$IMAGE" == "$NO_SMARTDNS_IMAGE" && "$ENABLE_PER_CLIENT_INGRESS" == "1" ]]; then
    err "当前选择的是无 SmartDNS 镜像，不能启用 per-client DNS ingress"
    return 1
  fi
  local spec
  for spec in "${PORT_MAP[@]}"; do
    [[ "$spec" == "-p" ]] && continue
    if [[ "$spec" =~ :80(/tcp)?$ ]] && [[ "$spec" != 127.0.0.1:* && "$spec" != "[::1]:"* ]]; then
      if [[ "${ALLOW_PUBLIC_WEB_BIND:-false}" != "true" ]]; then
        err "管理 Web 端口必须绑定 127.0.0.1 或 ::1；如确需直接公开，显式设置 ALLOW_PUBLIC_WEB_BIND=true"
        return 1
      fi
      warn "管理 Web 端口将绑定非 loopback 地址；请确认防火墙和访问控制已配置"
    fi
    if [[ "$spec" =~ :6055(/|$) ]]; then
      err "禁止在 PORT_MAP 中手工映射 6055；请使用 ENABLE_PER_CLIENT_INGRESS 以确保仅 loopback/routed-only 映射"
      return 1
    fi
  done
  if [[ "$ENABLE_PER_CLIENT_INGRESS" == "1" ]]; then
    local ingress_help
    ingress_help="$(docker network connect --help 2>&1)" || true
    [[ "$ingress_help" == *"--gw-priority"* ]] || { err "当前 Docker CLI 不支持 network connect --gw-priority"; return 1; }
  fi
  if [[ "$ENABLE_PER_CLIENT_INGRESS_IPV6" == "1" ]]; then
    python3 - /etc/s5m-agent-ingress/network.json <<'PY'
import ipaddress, json, os, stat, subprocess, sys
path = sys.argv[1]
try:
    st = os.stat(path, follow_symlinks=False)
    if not stat.S_ISREG(st.st_mode) or st.st_uid != 0 or st.st_mode & 0o077:
        raise ValueError("network.json must be root-owned mode 0600 or stricter")
    with open(path, encoding="utf-8") as stream:
        cfg = json.load(stream)
    if not all(cfg.get(key) for key in ("ipv6_subnet", "ipv6_gateway", "ipv6_address")):
        raise ValueError("network.json must define the IPv6 subnet, gateway and ingress address")
    if not any(ipaddress.ip_network(item, strict=True).version == 6 for item in cfg.get("client_cidrs", [])):
        raise ValueError("network.json must include at least one IPv6 client CIDR")
    bridge = json.loads(subprocess.check_output(["docker", "network", "inspect", "bridge"], text=True))[0]
    if not any(":" in item.get("Subnet", "") and item.get("Gateway") for item in bridge.get("IPAM", {}).get("Config", [])):
        raise ValueError("Docker default bridge must have an IPv6 gateway to preserve IPv6 egress")
    addresses = json.loads(subprocess.check_output(["ip", "-j", "addr", "show", "dev", cfg["interface"]], text=True))
    if not any(item.get("family") == "inet6" and item.get("scope") == "global" for dev in addresses for item in dev.get("addr_info", [])):
        raise ValueError("trusted host interface must have a global IPv6 address")
except Exception as exc:
    print(f"IPv6 ingress preflight failed: {exc}", file=sys.stderr)
    raise SystemExit(1)
PY
    [[ "$?" == "0" ]] || { err "IPv6 routed ingress prerequisites are not satisfied"; return 1; }
  fi
}

validate_ingress_port_publication() {
  [[ "$ENABLE_PER_CLIENT_INGRESS" == "1" ]] || return 0
  python3 - "$CONTAINER_NAME" "$ENABLE_PER_CLIENT_INGRESS_IPV6" <<'PY'
import json, subprocess, sys
name, ipv6 = sys.argv[1], sys.argv[2] == "1"
try:
    item = json.loads(subprocess.check_output(["docker", "inspect", name], text=True))[0]
    ports = item.get("NetworkSettings", {}).get("Ports") or {}
    for proto in ("udp", "tcp"):
        entries = ports.get(f"6055/{proto}") or []
        expected = 2 if ipv6 else 1
        if len(entries) != expected:
            raise ValueError(f"6055/{proto}: expected {expected} loopback-only mapping(s) before routed attach, got {entries}")
        v4 = [x for x in entries if x.get("HostIp") == "127.0.0.1" and str(x.get("HostPort", "")).isdigit() and 1 <= int(x["HostPort"]) <= 65535]
        if len(v4) != 1:
            raise ValueError(f"6055/{proto}: IPv4 mapping must bind only to 127.0.0.1 with ephemeral host port")
        if ipv6:
            v6 = [x for x in entries if x.get("HostIp") == "::1" and str(x.get("HostPort", "")).isdigit() and 1 <= int(x["HostPort"]) <= 65535]
            if len(v6) != 1:
                raise ValueError(f"6055/{proto}: IPv6 mapping must bind only to ::1 with ephemeral host port")
except Exception as exc:
    print(f"unsafe per-client DNS port publication: {exc}", file=sys.stderr)
    sys.exit(1)
PY
}

# Per-client ingress is an explicit deployment contract. Do not discard the
# previous container until the routed Docker endpoint is attached successfully.
provision_per_client_ingress() {
  [[ "$ENABLE_PER_CLIENT_INGRESS" == "1" ]] || return 0
  local helper="${1:-/usr/local/libexec/s5m-agent-ingress/network-lifecycle.py}"
  local network_config="${2:-/etc/s5m-agent-ingress/network.json}"
  local firewall_config="${3:-/etc/s5m-agent-ingress/config.json}"
  local previous_container="${4:-}"
  local -a provision_args=(provision --config "$network_config" --firewall-config "$firewall_config")
  if [[ ! -x "$helper" || ! -f "$network_config" || ! -f "$firewall_config" ]]; then
    err "per-client ingress 已启用，但缺少 host controller/network/firewall 配置"
    return 1
  fi
  if [[ -n "$previous_container" ]]; then
    provision_args+=(--previous-container "$previous_container")
  fi
  if ! "$helper" "${provision_args[@]}"; then
    err "routed Docker ingress provisioning 失败"
    return 1
  fi
  log "Routed DNS ingress network attached; firewall/physical proof gates remain enforced."
}

verify_container() {
  log "等待容器进入健康状态（最多 120 秒）..."
  local deadline=$((SECONDS + 120)) state="unknown" health="unknown"
  while (( SECONDS < deadline )); do
    state="$(docker inspect "${CONTAINER_NAME}" --format '{{.State.Status}}' 2>/dev/null || echo missing)"
    health="$(docker inspect "${CONTAINER_NAME}" \
      --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' 2>/dev/null || echo unknown)"
    if [[ "${state}" != "running" ]]; then
      err "新容器未处于 running 状态：${state}"
      break
    fi
    case "${health}" in
      healthy|n/a) break ;;
      unhealthy) err "新容器健康检查失败"; break ;;
      starting) sleep 2 ;;
      *) err "无法读取容器健康状态：${health}"; break ;;
    esac
  done
  if [[ "${state}" != "running" || ( "${health}" != "healthy" && "${health}" != "n/a" ) ]]; then
    err "容器启动/健康验证失败（state=${state}, health=${health}）"
    docker logs --tail=80 "${CONTAINER_NAME}" 2>&1 || true
    return 1
  fi

  if ! validate_ingress_port_publication; then
    err "per-client DNS 6055 端口映射不安全"
    return 1
  fi

  log "当前状态："
  docker ps --filter "name=^/${CONTAINER_NAME}$" || true
  log "Health: ${health}"
  log "容器设备与权限："
  docker inspect "${CONTAINER_NAME}" --format \
    '  Devices: {{json .HostConfig.Devices}}
  CapAdd : {{json .HostConfig.CapAdd}}' 2>/dev/null || true
  log "镜像 digest（确认是刚拉下来的最新版）："
  docker image inspect "${IMAGE}" \
    --format '  {{.Id}}  {{index .RepoDigests 0}}' 2>/dev/null || true
  log "最近 50 行日志："
  docker logs --tail=50 "${CONTAINER_NAME}" 2>&1 || true
  log "TUN 相关日志（若有）："
  docker logs "${CONTAINER_NAME}" 2>&1 | grep -iE 'tun|error|fatal' | tail -10 || true
  log "监听端口："
  ss -lntup 2>/dev/null | grep -E ':(80|7890|6053)\b' || echo "  （无匹配，稍后再查看）"
  log "容器基础健康检查通过；per-client ingress provisioning 由部署事务单独验收。数据目录：${DATA_DIR}"
  return 0
}

# ---------- 拉取镜像 ----------
do_pull() {
  log "拉取镜像 ${IMAGE}"
  docker pull "${IMAGE}"
  docker image inspect "${IMAGE}" \
    --format '  当前镜像: {{.Id}}  {{index .RepoDigests 0}}' 2>/dev/null || true
}

# 拉取并切换到独立无 SmartDNS 镜像；不触碰现有容器和数据卷
do_pull_no_smartdns() {
  log "拉取无 SmartDNS 镜像 ${NO_SMARTDNS_IMAGE}"
  if ! docker pull "${NO_SMARTDNS_IMAGE}"; then
    err "无 SmartDNS 镜像拉取失败，当前镜像选择保持不变"
    return 1
  fi

  if ! docker image inspect "${NO_SMARTDNS_IMAGE}" >/dev/null 2>&1; then
    err "镜像拉取后本地检查失败"
    return 1
  fi

  IMAGE="${NO_SMARTDNS_IMAGE}"
  ENABLE_PER_CLIENT_INGRESS="0"
  ENABLE_PER_CLIENT_INGRESS_IPV6="0"
  log "已切换当前部署镜像为：${IMAGE}；无 SmartDNS 镜像自动关闭 per-client DNS ingress"
  save_config
  warn "当前运行中的容器不会被更改；如需使用无 SmartDNS 镜像，请执行“1) 重新部署”"
  warn "重新部署会保留 ${DATA_DIR} 中的数据"
}

# A failed docker stop must never be treated as success. Verify the
# daemon's observed state before renaming a container or deleting its data.
stop_container_checked() {
  local name="$1" state
  if ! docker stop "${name}" >/dev/null 2>&1; then
    state="$(docker inspect "${name}" --format '{{.State.Status}}' 2>/dev/null)" || {
      err "停止命令失败且无法确认容器状态：${name}"
      return 1
    }
    if [[ "${state}" != "exited" && "${state}" != "created" ]]; then
      err "停止容器失败，当前状态为 ${state}：${name}"
      return 1
    fi
  fi
  state="$(docker inspect "${name}" --format '{{.State.Status}}' 2>/dev/null)" || {
    err "停止后无法确认容器状态：${name}"
    return 1
  }
  [[ "${state}" == "exited" || "${state}" == "created" ]] || {
    err "容器仍未停止（${state}）：${name}"
    return 1
  }
}

# ---------- 重建 / 部署 ----------
restore_previous_container() {
  local backup_container="$1"
  [[ -n "${backup_container}" ]] || return 0
  if ! docker inspect "${backup_container}" >/dev/null 2>&1; then
    return 0
  fi
  warn "新容器部署失败，正在恢复旧容器 ${backup_container}"
  docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
  if ! docker rename "${backup_container}" "${CONTAINER_NAME}"; then
    err "旧容器重命名恢复失败，请手动恢复：${backup_container}"
    return 1
  fi
  if ! docker start "${CONTAINER_NAME}" >/dev/null; then
    err "旧容器恢复启动失败，请检查容器日志"
    return 1
  fi
  log "旧容器已恢复并启动"
  return 0
}

# Restore the verified pre-reset archive before restarting a container whose
# bind mount still points at DATA_DIR. Never silently start it with an empty
# replacement directory after a failed full reset.
restore_wiped_data() {
  local backup_path="${1:-}"
  if [[ -n "${backup_path}" && -f "${backup_path}" ]]; then
    log "从已验证备份恢复数据：${backup_path}"
    rm -rf -- "${DATA_DIR}" || {
      err "无法清理失败部署留下的数据目录：${DATA_DIR}"
      return 1
    }
    if ! tar -C "$(dirname "${DATA_DIR}")" -xzf "${backup_path}"; then
      err "数据备份恢复失败，请保留备份文件：${backup_path}"
      return 1
    fi
    [[ -d "${DATA_DIR}" && ! -L "${DATA_DIR}" ]] || {
      err "数据恢复后目录校验失败：${DATA_DIR}"
      return 1
    }
    return 0
  fi

  # No prior directory existed; restore the original empty state.
  rm -rf -- "${DATA_DIR}" && install -d -m 0700 -- "${DATA_DIR}"
}

do_recreate() {
  local remove_image="${1:-false}"
  local wipe_data="${2:-false}"
  local backup_container=""
  local wipe_backup_path=""

  # Validate every existing path component before mkdir, bind-mount, or deletion.
  validate_data_dir_path || return 1
  prepare_ingress_attestation_dir || return 1

  # Confirm destructive intent before touching the current container or data.
  if [[ "${wipe_data}" == "true" ]] && ! confirm_data_wipe; then
    return 1
  fi
  if [[ ${#DEVICE_MAP[@]} -gt 0 ]]; then
    check_host_tun || warn "宿主机 TUN 不可用，Mihomo 的 TUN 模式可能无法启动（其余功能不受影响）"
  fi

  # Validate all ingress publication and router-family prerequisites before
  # pulling or stopping the existing service.
  validate_ingress_options || return 1
  # Validate ports and pull the candidate image while the current service is
  # still running. Registry/network failure must never take the old Agent offline.
  if ! check_port_conflict; then
    err "端口预检失败，已中止"
    return 1
  fi
  log "拉取镜像 ${IMAGE}"
  if ! docker pull "${IMAGE}"; then
    err "拉取镜像失败，现有容器保持不变"
    return 1
  fi
  # Resolve and validate the candidate before stopping, renaming or removing
  # the current container/data. Start the candidate by immutable image ID.
  local image_id
  if ! image_id="$(resolve_image_id "${IMAGE}")"; then
    err "镜像校验失败，现有容器和数据保持不变"
    return 1
  fi
  log "已固定本次部署镜像：${image_id}"

  if [[ "${wipe_data}" == "true" ]]; then
    # Stop and rename the old container so its exact runtime configuration
    # remains available for rollback until the replacement is fully accepted.
    if container_exists; then
      log "停止旧容器，准备备份并保留回滚副本"
      if ! stop_container_checked "${CONTAINER_NAME}"; then
        err "无法确认旧容器已停止；为保护数据，取消清理"
        return 1
      fi
      backup_container="${CONTAINER_NAME}-rollback-$(date +%s)-${BASHPID}"
    fi

    if [[ -d "${DATA_DIR}" ]]; then
      wipe_backup_path="${DATA_DIR}.backup.$(date -u +%Y%m%dT%H%M%SZ).${BASHPID}.tar.gz"
      if ! command -v tar >/dev/null 2>&1; then
        err "找不到 tar，拒绝删除持久化数据"
        [[ -z "${backup_container}" ]] || docker start "${CONTAINER_NAME}" >/dev/null 2>&1 || true
        return 1
      fi
      log "破坏性清理前备份持久化数据到 ${wipe_backup_path}"
      if ! tar -C "$(dirname "${DATA_DIR}")" -czf "${wipe_backup_path}" "$(basename "${DATA_DIR}")" ||
         ! tar -tzf "${wipe_backup_path}" >/dev/null 2>&1; then
        err "数据备份或完整性校验失败，拒绝删除数据"
        rm -f -- "${wipe_backup_path}"
        [[ -z "${backup_container}" ]] || docker start "${CONTAINER_NAME}" >/dev/null 2>&1 || true
        return 1
      fi
      log "数据备份及完整性校验通过"
    fi

    if [[ -n "${backup_container}" ]]; then
      if ! docker rename "${CONTAINER_NAME}" "${backup_container}"; then
        err "无法保留旧容器回滚副本，取消完整重建"
        docker start "${CONTAINER_NAME}" >/dev/null 2>&1 || true
        return 1
      fi
      local wipe_backup_state
      wipe_backup_state="$(docker inspect "${backup_container}" --format '{{.State.Status}}' 2>/dev/null)" || wipe_backup_state="unknown"
      if [[ "${wipe_backup_state}" != "exited" && "${wipe_backup_state}" != "created" ]]; then
        err "旧容器暂存后状态异常（${wipe_backup_state}），取消完整重建"
        restore_previous_container "${backup_container}" || true
        return 1
      fi
    fi

    if [[ -d "${DATA_DIR}" || -L "${DATA_DIR}" ]]; then
      log "删除旧数据目录 ${DATA_DIR}"
      if ! rm -rf -- "${DATA_DIR}"; then
        err "删除旧数据目录失败，正在恢复原数据和容器"
        restore_wiped_data "${wipe_backup_path}" || true
        restore_previous_container "${backup_container}" || true
        return 1
      fi
    fi
    if ! install -d -m 0700 -- "${DATA_DIR}"; then
      err "无法创建干净的数据目录，正在恢复原数据和容器"
      restore_wiped_data "${wipe_backup_path}" || true
      restore_previous_container "${backup_container}" || true
      return 1
    fi
  else
    warn "保留现有数据目录 ${DATA_DIR}"
    if ! install -d -m 0700 -- "${DATA_DIR}"; then
      err "无法创建数据目录，现有容器保持不变"
      return 1
    fi
    if container_exists; then
      backup_container="${CONTAINER_NAME}-rollback-$(date +%s)-${BASHPID}"
      log "停止旧容器并保留回滚副本：${backup_container}"
      if ! stop_container_checked "${CONTAINER_NAME}"; then
        err "无法确认旧容器已停止，已取消部署且保留原容器"
        return 1
      fi
      if ! docker rename "${CONTAINER_NAME}" "${backup_container}"; then
        docker start "${CONTAINER_NAME}" >/dev/null 2>&1 || true
        err "无法保留旧容器回滚副本，已取消部署"
        return 1
      fi
      local backup_state
      backup_state="$(docker inspect "${backup_container}" --format '{{.State.Status}}' 2>/dev/null)" || backup_state="unknown"
      if [[ "${backup_state}" != "exited" && "${backup_state}" != "created" ]]; then
        err "旧容器暂存后状态不是已停止（${backup_state}），取消部署并恢复旧容器"
        restore_previous_container "${backup_container}" || true
        return 1
      fi
    fi
  fi

  local -a effective_port_map=("${PORT_MAP[@]}")
  if [[ "$ENABLE_PER_CLIENT_INGRESS" == "1" ]]; then
    effective_port_map+=("-p" "127.0.0.1::6055/udp" "-p" "127.0.0.1::6055/tcp")
    if [[ "$ENABLE_PER_CLIENT_INGRESS_IPV6" == "1" ]]; then
      effective_port_map+=("-p" "[::1]::6055/udp" "-p" "[::1]::6055/tcp")
    fi
  fi

  log "启动新容器 ${CONTAINER_NAME}"
  if ! docker run -d \
      --name "${CONTAINER_NAME}" \
      --restart "${RESTART_POLICY}" \
      "${effective_port_map[@]}" \
      "${DEVICE_MAP[@]}" \
      "${CAP_ADD[@]}" \
      -v "${DATA_DIR}:/data" \
      -v "/run/s5m-agent-ingress:/run/s5m-agent-ingress:ro" \
      -e TZ="${TZ_VAL}" \
      "${EXTRA_ENVS[@]}" \
      "${image_id}" >/dev/null; then
    err "启动新容器失败"
    if docker ps -a --format '{{.Names}}' | grep -qx "${CONTAINER_NAME}"; then
      docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    fi
    if [[ "${wipe_data}" == "true" ]]; then restore_wiped_data "${wipe_backup_path}" || true; fi
    restore_previous_container "${backup_container}" || true
    return 1
  fi

  if ! verify_container; then
    err "新容器健康检查未通过"
    docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    if [[ "${wipe_data}" == "true" ]]; then restore_wiped_data "${wipe_backup_path}" || true; fi
    restore_previous_container "${backup_container}" || true
    return 1
  fi

  if ! provision_per_client_ingress "" "" "" "$backup_container"; then
    err "per-client ingress provisioning 未完成，正在回滚新容器"
    docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    if [[ "${wipe_data}" == "true" ]]; then restore_wiped_data "${wipe_backup_path}" || true; fi
    if restore_previous_container "${backup_container}"; then
      if [[ "$ENABLE_PER_CLIENT_INGRESS" == "1" &&
            -x /usr/local/libexec/s5m-agent-ingress/controller.py &&
            -f /etc/s5m-agent-ingress/config.json ]]; then
        if /usr/local/libexec/s5m-agent-ingress/controller.py apply; then
          if [[ -n "${backup_container}" && -x /usr/local/libexec/s5m-agent-ingress/network-lifecycle.py &&
                -f /etc/s5m-agent-ingress/network.json ]]; then
            /usr/local/libexec/s5m-agent-ingress/network-lifecycle.py provision \
              --config /etc/s5m-agent-ingress/network.json \
              --firewall-config /etc/s5m-agent-ingress/config.json ||
              warn "旧容器已恢复，但 routed ingress endpoint 重新挂载失败；per-client 保持 fail-closed。"
          fi
        else
          warn "旧容器回滚后无法刷新 host ingress attestation；per-client 保持 fail-closed。"
        fi
      fi
    fi
    return 1
  fi

  if [[ -n "${backup_container}" ]]; then
    log "新容器健康且 ingress provisioning 通过，删除回滚副本 ${backup_container}"
    docker rm "${backup_container}" >/dev/null 2>&1 || warn "回滚副本未能清理，可手动删除"
  fi
  if [[ "${remove_image}" == "true" ]]; then
    log "清理旧的 dangling 镜像"
    docker image prune -f >/dev/null 2>&1 || true
  fi
  return 0
}

# ---------- 生命周期控制 ----------
do_start() {
  if ! container_exists; then warn "容器 ${CONTAINER_NAME} 不存在，请先部署"; return 1; fi
  log "启动 ${CONTAINER_NAME}"
  docker start "${CONTAINER_NAME}"
}

do_stop() {
  if ! container_exists; then warn "容器 ${CONTAINER_NAME} 不存在"; return 1; fi
  log "停止 ${CONTAINER_NAME}"
  docker stop "${CONTAINER_NAME}"
}

do_restart() {
  if ! container_exists; then warn "容器 ${CONTAINER_NAME} 不存在，请先部署"; return 1; fi
  log "重启 ${CONTAINER_NAME}"
  docker restart "${CONTAINER_NAME}"
}

do_remove() {
  if ! container_exists; then warn "容器 ${CONTAINER_NAME} 不存在"; return 1; fi
  read -rp "确认删除容器 ${CONTAINER_NAME}？（数据目录将保留）[y/N]: " ans
  [[ "${ans}" =~ ^[Yy]$ ]] || { warn "已取消"; return 1; }
  docker stop "${CONTAINER_NAME}" >/dev/null 2>&1 || true
  docker rm "${CONTAINER_NAME}" >/dev/null 2>&1 || true
  log "已删除容器 ${CONTAINER_NAME}"
}

# ---------- 查看：日志 / 详情 / 镜像 / 容器 ----------
do_logs_follow() {
  if ! container_exists; then warn "容器 ${CONTAINER_NAME} 不存在"; return 1; fi
  echo "按 Ctrl+C 停止查看日志，返回菜单"
  local pid
  docker logs -f --tail=100 "${CONTAINER_NAME}" &
  pid=$!
  trap "kill ${pid} 2>/dev/null || true" INT
  wait "${pid}" 2>/dev/null || true
  trap - INT
  echo
}

do_logs_tail() {
  if ! container_exists; then warn "容器 ${CONTAINER_NAME} 不存在"; return 1; fi
  docker logs --tail=200 "${CONTAINER_NAME}" 2>&1 || true
}

do_inspect() {
  if ! container_exists; then warn "容器 ${CONTAINER_NAME} 不存在"; return 1; fi
  docker inspect "${CONTAINER_NAME}" | sed -n '1,200p'
}

do_list_images() {
  log "本地镜像列表："
  echo
  docker images \
    --format 'table {{.Repository}}\t{{.Tag}}\t{{.ID}}\t{{.Size}}\t{{.CreatedSince}}' \
    || { warn "获取镜像列表失败"; return 1; }
  echo
  if docker image inspect "${IMAGE}" >/dev/null 2>&1; then
    log "当前配置镜像：${IMAGE}（本地已存在）"
    docker image inspect "${IMAGE}" --format \
'  ID     : {{.Id}}
  Digest : {{index .RepoDigests 0}}
  Size   : {{.Size}}
  Created: {{.Created}}'
  else
    warn "当前配置镜像：${IMAGE}（本地不存在，需先拉取）"
  fi
}

do_list_containers() {
  log "全部容器（含已停止）："
  echo
  docker ps -a \
    --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' \
    || { warn "获取容器列表失败"; return 1; }
  echo
  if container_exists; then
    log "当前管理容器 ${CONTAINER_NAME} 状态：$(container_status)"
  else
    warn "当前管理容器 ${CONTAINER_NAME} 不存在"
  fi
}

# ---------- 交互式修改配置 ----------
change_name() {
  read -rp "新容器名称 [${CONTAINER_NAME}]: " input
  [[ -z "${input}" ]] && { warn "未修改"; return; }
  CONTAINER_NAME="${input}"
  log "容器名称已更新（需重建容器生效）"
  warn "提示：要长期生效请选 19) 保存配置"
}

change_image() {
  read -rp "新镜像地址 [${IMAGE}]: " input
  [[ -z "${input}" ]] && { warn "未修改"; return; }
  IMAGE="${input}"
  log "镜像已更新（需重建容器生效）"
  warn "提示：要长期生效请选 19) 保存配置"
}

change_data_dir() {
  read -rp "新数据目录 [${DATA_DIR}]: " input
  [[ -z "${input}" ]] && { warn "未修改"; return; }
  DATA_DIR="${input}"
  log "数据目录已更新（需重建容器生效）"
  warn "提示：要长期生效请选 19) 保存配置"
}

change_ports() {
  echo "当前端口映射: $(ports_display)"
  echo "请输入新的端口映射，用空格分隔，带协议（例如: 80:80/tcp 127.0.0.1:7890:7890/tcp 127.0.0.1:7890:7890/udp）"
  read -rp "> " input
  [[ -z "${input}" ]] && { warn "未修改"; return; }
  local new_ports=() m
  for m in ${input}; do
    new_ports+=("-p" "${m}")
  done
  PORT_MAP=("${new_ports[@]}")
  log "端口映射已更新（需重建容器生效）"
  warn "提示：要长期生效请选 19) 保存配置"
}

change_tz() {
  read -rp "新时区 [${TZ_VAL}]: " input
  [[ -z "${input}" ]] && { warn "未修改"; return; }
  TZ_VAL="${input}"
  log "时区已更新（需重建容器生效）"
  warn "提示：要长期生效请选 19) 保存配置"
}

change_restart_policy() {
  echo "可选: no | on-failure | always | unless-stopped"
  read -rp "新重启策略 [${RESTART_POLICY}]: " input
  [[ -z "${input}" ]] && { warn "未修改"; return; }
  case "${input}" in
    no|on-failure|always|unless-stopped) RESTART_POLICY="${input}"; log "重启策略已更新（需重建容器生效）" ;;
    *) warn "无效的重启策略" ;;
  esac
  warn "提示：要长期生效请选 19) 保存配置"
}

# 切换 TUN 映射（设备 + 权限）
toggle_tun() {
  echo "当前 TUN 设备映射: $(device_display)"
  echo "当前 Capability  : $(caps_display)"
  read -rp "启用 TUN 设备映射与 NET_ADMIN/NET_RAW？[Y/n]: " ans
  if [[ "${ans}" =~ ^[Nn]$ ]]; then
    DEVICE_MAP=()
    CAP_ADD=()
    log "已关闭 TUN 映射与相关 Capability（需重建容器生效）"
  else
    DEVICE_MAP=( "--device" "/dev/net/tun:/dev/net/tun" )
    CAP_ADD=( "--cap-add" "NET_ADMIN" "--cap-add" "NET_RAW" )
    log "已开启 TUN 映射与 NET_ADMIN/NET_RAW（需重建容器生效）"
    check_host_tun || true
  fi
  warn "提示：要长期生效请选 19) 保存配置"
}

toggle_per_client_ingress() {
  read -rp "启用 per-client routed DNS ingress？[y/N]: " ans
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    ENABLE_PER_CLIENT_INGRESS="1"
    read -rp "同时启用 IPv6 ingress？（要求 Docker default bridge 与可信接口均已启用 IPv6）[y/N]: " ipv6_ans
    if [[ "$ipv6_ans" =~ ^[Yy]$ ]]; then
      ENABLE_PER_CLIENT_INGRESS_IPV6="1"
    else
      ENABLE_PER_CLIENT_INGRESS_IPV6="0"
    fi
    if ! validate_ingress_options; then
      ENABLE_PER_CLIENT_INGRESS="0"
      ENABLE_PER_CLIENT_INGRESS_IPV6="0"
      warn "Per-client ingress 前置条件未满足，已保持关闭"
      return 1
    fi
    log "Per-client ingress 已启用；保存配置并重新部署后，还需按 host-ingress 文档执行网络 provision 和物理 LAN 验收"
  else
    ENABLE_PER_CLIENT_INGRESS="0"
    ENABLE_PER_CLIENT_INGRESS_IPV6="0"
    log "Per-client ingress 已关闭（需保存并重新部署生效）"
  fi
}

# ---------- 菜单 ----------
show_menu() {
  echo
  echo "════════════════════════════════════════════════════"
  echo "            s5m-agent 容器管理"
  echo "════════════════════════════════════════════════════"
  printf "  容器名称 : %s\n" "${CONTAINER_NAME}"
  printf "  镜像     : %s\n" "${IMAGE}"
  printf "  数据目录 : %s\n" "${DATA_DIR}"
  printf "  端口映射 : %s\n" "$(ports_display)"
  printf "  TUN 设备 : %s\n" "$(device_display)"
  printf "  Capability: %s\n" "$(caps_display)"
  printf "  时区     : %s\n" "${TZ_VAL}"
  printf "  重启策略 : %s\n" "${RESTART_POLICY}"
  printf "  Per-client ingress: %s (IPv6: %s)\n" "${ENABLE_PER_CLIENT_INGRESS}" "${ENABLE_PER_CLIENT_INGRESS_IPV6}"
  printf "  状态     : %s\n" "$(container_status)"
  echo "────────────────────────────────────────────────────"
  echo "  ── 常用操作 ──"
  echo "  1)  重新部署（更新镜像 + 重建容器，保留数据）"
  echo "  2)  拉取最新镜像（不重启容器）"
  echo "  3)  启动容器"
  echo "  4)  重启容器"
  echo "  5)  停止容器"
  echo "  6)  删除容器（保留数据目录）"
  echo "  ── 运行状态 / 诊断 ──"
  echo "  7)  查看实时日志（Ctrl+C 返回菜单）"
  echo "  8)  查看最近 200 行日志"
  echo "  9)  显示当前容器详情（inspect）"
  echo "  10) 查看本地镜像列表（含当前镜像详情）"
  echo "  11) 查看全部容器列表（含已停止）"
  echo "  ── 部署配置 ──"
  echo "  12) 修改容器名称"
  echo "  13) 修改镜像"
  echo "  14) 修改数据目录"
  echo "  15) 修改端口映射"
  echo "  16) 修改时区"
  echo "  17) 修改重启策略"
  echo "  18) 切换 TUN 映射（--device /dev/net/tun + NET_ADMIN/NET_RAW）"
  echo "  19) 切换 Per-client routed DNS ingress（默认关闭）"
  echo "  20) 拉取并选择无 SmartDNS 镜像（ghcr.io/tony855/s5m-agent:dev）"
  echo "  21) 保存配置到文件（${CONFIG_FILE}）"
  echo "  ── 高风险操作 ──"
  echo "  22) 完整重建（删除容器、镜像和数据后重新部署；需要二次确认）"
  echo "  0)  退出"
  echo "════════════════════════════════════════════════════"
}

main_menu() {
  require_root
  while true; do
    show_menu
    read -rp "请选择操作: " choice || break
    case "${choice}" in
      1)  do_recreate false false || warn "操作失败" ;;
      2)  do_pull                 || warn "拉取失败" ;;
      3)  do_start                || true ;;
      4)  do_restart              || true ;;
      5)  do_stop                 || true ;;
      6)  do_remove               || true ;;
      7)  do_logs_follow          || true ;;
      8)  do_logs_tail            || true ;;
      9)  do_inspect              || true ;;
      10) do_list_images          || true ;;
      11) do_list_containers      || true ;;
      12) change_name ;;
      13) change_image ;;
      14) change_data_dir ;;
      15) change_ports ;;
      16) change_tz ;;
      17) change_restart_policy ;;
      18) toggle_tun ;;
      19) toggle_per_client_ingress ;;
      20) do_pull_no_smartdns || warn "无 SmartDNS 镜像拉取/切换失败" ;;
      21) save_config ;;
      22)
        warn "高风险操作：将删除容器、镜像及持久化数据目录"
        do_recreate true true || warn "完整重建失败"
        ;;
      0|q|Q|exit) log "退出"; break ;;
      *) warn "无效选项，请重新选择" ;;
    esac
  done
}

# ---------- 自动化部署（兼容原脚本） ----------
exec_deploy_auto() {
  require_root

  local remove_image="false"
  local wipe="${WIPE_DATA}"

  if [[ "${FULL_RESET}" == "true" ]]; then
    remove_image="true"
    wipe="true"
  fi

  if [[ "${CLEAN_LEGACY_IMAGES}" == "true" ]]; then
    log "清理旧仓库 s5m-agent:local / s5m-agent:amd64-test"
    docker rmi -f s5m-agent:local s5m-agent:amd64-test >/dev/null 2>&1 || true
  fi

  do_recreate "${remove_image}" "${wipe}"

  log "常用命令："
  echo "  docker logs -f ${CONTAINER_NAME}"
  echo "  docker restart ${CONTAINER_NAME}"
  echo "  docker inspect ${CONTAINER_NAME} --format '{{.State.Health.Status}}'"
  if [[ "$ENABLE_PER_CLIENT_INGRESS" == "1" ]]; then
    echo
    echo "Per-client DNS ingress 的 routed network provision 已自动尝试；请确认上方结果。"
    echo "仍需配置上游路由器静态路由并完成真实 LAN UDP/TCP 源地址验收。"
  fi
  echo
  echo "提示：不带参数运行本脚本可进入交互式管理菜单"
}

# ---------- 入口 ----------
case "${1:-menu}" in
  deploy|--auto|auto)
    exec_deploy_auto
    ;;
  menu|"")
    main_menu
    ;;
  -h|--help|help)
    cat <<EOF
用法: $0 [menu|deploy]
  menu   交互式管理菜单（默认）
  deploy 直接执行自动部署（读取环境变量 FULL_RESET / WIPE_DATA / CLEAN_LEGACY_IMAGES）

配置文件: ${CONFIG_FILE}（保存后下次启动自动加载）
EOF
    ;;
  *)
    err "未知参数: $1"
    echo "使用 '$0 --help' 查看帮助"
    exit 1
    ;;
esac
