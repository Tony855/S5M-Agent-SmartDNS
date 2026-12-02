#!/usr/bin/env bash
# XrayH IPv6 Batch: one public IPv4 ingress, automatically discovered IPv6 egress pool.
# Version: 2.5.0
set -Eeuo pipefail
umask 077

VERSION="2.5.0"
CONFIG_DIR="/etc/xrayH-ipv6-batch"
MANAGER_SETTINGS_FILE="$CONFIG_DIR/manager.env"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="/etc/systemd/system/xrayH-ipv6-batch.service"
LOG_DIR="/var/log/xrayH-ipv6-batch"
STATE_FILE="$CONFIG_DIR/instances.tsv"
CLIENT_CONFIG_DIR="$CONFIG_DIR/clients"
XRAY_BIN="${XRAY_BIN:-}"
PUBLIC_IPV4="${PUBLIC_IPV4:-}"
LISTEN_IPV4="${LISTEN_IPV4:-}"
ENV_PORT_BASE_SET="${PORT_BASE+x}"
ENV_PROTOCOLS_SET="${PROTOCOLS+x}"
ENV_MAX_INSTANCES_SET="${MAX_INSTANCES+x}"
ENV_PROBE_JOBS_SET="${IPV6_PROBE_JOBS+x}"
ENV_PROBE_CONNECT_SET="${IPV6_PROBE_CONNECT_TIMEOUT+x}"
ENV_PROBE_TIMEOUT_SET="${IPV6_PROBE_TIMEOUT+x}"
ENV_PROBE_TOTAL_SET="${IPV6_PROBE_TOTAL_TIMEOUT+x}"
PORT_BASE="${PORT_BASE:-21080}"
PROTOCOL="${PROTOCOL:-socks}"
PROTOCOLS="${PROTOCOLS:-$PROTOCOL}"
UUID="${UUID:-}"
USERNAME="${USERNAME:-}"
PASSWORD="${PASSWORD:-}"
EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
MAX_INSTANCES="${MAX_INSTANCES:-256}"
IPV6_PROBE_JOBS="${IPV6_PROBE_JOBS:-32}"
IPV6_PROBE_CONNECT_TIMEOUT="${IPV6_PROBE_CONNECT_TIMEOUT:-2}"
IPV6_PROBE_TIMEOUT="${IPV6_PROBE_TIMEOUT:-5}"
IPV6_PROBE_TOTAL_TIMEOUT="${IPV6_PROBE_TOTAL_TIMEOUT:-20}"
OLD_ENABLED=0
OLD_ACTIVE=0
CANDIDATES=()
VALIDATED=()
VALID_PROTOCOLS=()

log(){ printf '[XrayH-batch] %s\n' "$*"; }
die(){ log "错误：$*" >&2; exit 1; }
load_manager_settings(){
 [[ -f "$MANAGER_SETTINGS_FILE" && ! -L "$MANAGER_SETTINGS_FILE" ]] || return 0
 local key value
 while IFS='=' read -r key value; do
   case "$key" in
     PORT_BASE) [[ -n "$ENV_PORT_BASE_SET" ]] || PORT_BASE="$value" ;;
     PROTOCOLS) [[ -n "$ENV_PROTOCOLS_SET" ]] || PROTOCOLS="$value" ;;
     MAX_INSTANCES) [[ -n "$ENV_MAX_INSTANCES_SET" ]] || MAX_INSTANCES="$value" ;;
     IPV6_PROBE_JOBS) [[ -n "$ENV_PROBE_JOBS_SET" ]] || IPV6_PROBE_JOBS="$value" ;;
     IPV6_PROBE_CONNECT_TIMEOUT) [[ -n "$ENV_PROBE_CONNECT_SET" ]] || IPV6_PROBE_CONNECT_TIMEOUT="$value" ;;
     IPV6_PROBE_TIMEOUT) [[ -n "$ENV_PROBE_TIMEOUT_SET" ]] || IPV6_PROBE_TIMEOUT="$value" ;;
     IPV6_PROBE_TOTAL_TIMEOUT) [[ -n "$ENV_PROBE_TOTAL_SET" ]] || IPV6_PROBE_TOTAL_TIMEOUT="$value" ;;
   esac
 done < "$MANAGER_SETTINGS_FILE"
}
load_manager_settings
usage(){
cat <<'EOF'
XrayH IPv6 Batch 2.5.0
自动读取网卡全部可用公网 IPv6：每个 IPv6 对应一个独立入站端口。
所有客户端连接同一公网 IPv4，使用不同端口选择不同 IPv6 出口。

用法：
  sudo ./XrayH-ipv6-batch.sh [--menu|--scan|--install|--status|--rotate-credentials [all|socks|http|vmess|实例序号]|--help]

可选环境变量：
  PUBLIC_IPV4       客户端连接的公网 IPv4（自动探测失败时必填）
  LISTEN_IPV4       本机绑定 IPv4；NAT 环境可设为本机私网 IPv4
  PORT_BASE         起始端口，默认 21080，后续 IPv6 递增
  PROTOCOL          兼容旧配置：单协议 socks/http/vmess，默认 socks
  PROTOCOLS         多协议列表，逗号分隔：socks,http,vmess
  USERNAME/PASSWORD SOCKS/HTTP 账号密码（不提供则自动生成）
  UUID              VMess 用户 UUID（不提供则自动生成）
  EGRESS_STRATEGY   ForceIPv6（默认）或 UseIPv6
  MAX_INSTANCES     最大实例数，默认 256
  IPV6_PROBE_JOBS   IPv6 并发检测数，默认 32，范围 1-64
  IPV6_PROBE_CONNECT_TIMEOUT 单地址连接超时秒数，默认 2
  IPV6_PROBE_TIMEOUT 单地址公网验证超时秒数，默认 5
  IPV6_PROBE_TOTAL_TIMEOUT 本轮检测等待上限秒数，默认 20
  XRAY_BIN          Xray 二进制绝对路径

示例：
  sudo ./XrayH-ipv6-batch.sh --scan
  sudo ./XrayH-ipv6-batch.sh --install
  sudo ./XrayH-ipv6-batch.sh --rotate-credentials

首次安装会在 Debian/Ubuntu 上补齐依赖；缺少 Xray 时自动安装已校验的官方核心 v26.11.9（x86_64）。
EOF
}
need_root(){ [[ $EUID -eq 0 ]] || die "请使用 root 运行"; }
deps(){
 local x
 for x in ip python3 curl systemctl install mktemp awk sed grep cut chmod chown cp mv; do
   command -v "$x" >/dev/null 2>&1 || die "缺少依赖：$x"
 done
}
install_xray_core(){
 local arch version url expected_sha tmp_dir staged_version
 arch="$(uname -m)"
 case "$arch" in
   x86_64|amd64) ;;
   *) die "当前架构 $arch 尚无经过验证的 Xray 核心校验值；请手动安装 Xray 并设置 XRAY_BIN" ;;
 esac
 command -v unzip >/dev/null 2>&1 || die "缺少 unzip，无法安全安装 Xray 核心"
 command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum，无法校验 Xray 核心"
 version="v26.11.9"
 expected_sha="b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82"
 url="https://github.com/XTLS/Xray-core/releases/download/$version/Xray-linux-64.zip"
 tmp_dir="$(mktemp -d)" || die "无法创建 Xray 核心临时目录"
 if ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 300 "$url" -o "$tmp_dir/xray.zip"; then
   rm -rf "$tmp_dir"
   die "下载 Xray 核心失败：$url"
 fi
 if ! printf '%s  %s\n' "$expected_sha" "$tmp_dir/xray.zip" | sha256sum --check --status; then
   rm -rf "$tmp_dir"
   die "Xray 核心 SHA256 校验失败，拒绝安装"
 fi
 if ! unzip -p "$tmp_dir/xray.zip" xray > "$tmp_dir/xray"; then
   rm -rf "$tmp_dir"
   die "无法从官方压缩包提取 Xray 二进制"
 fi
 chmod 0755 "$tmp_dir/xray" || { rm -rf "$tmp_dir"; die "无法设置 Xray 核心执行权限"; }
 staged_version="$("$tmp_dir/xray" version 2>/dev/null | head -n 1 | awk '{print $2}')"
 if [[ "$staged_version" != "26.11.9" ]]; then
   rm -rf "$tmp_dir"
   die "Xray 核心版本不匹配，期望 26.11.9，实际 ${staged_version:-unknown}"
 fi
 install -d -o root -g root -m 0755 /usr/local/bin || { rm -rf "$tmp_dir"; die "无法创建 /usr/local/bin"; }
 local install_tmp
 install_tmp="$(mktemp /usr/local/bin/.xray.new.XXXXXX)" || { rm -rf "$tmp_dir"; die "无法创建核心安装暂存文件"; }
 install -o root -g root -m 0755 "$tmp_dir/xray" "$install_tmp" || { rm -f "$install_tmp"; rm -rf "$tmp_dir"; die "无法写入 Xray 核心暂存文件"; }
 mv -f "$install_tmp" /usr/local/bin/xray || { rm -f "$install_tmp"; rm -rf "$tmp_dir"; die "无法原子安装 Xray 核心"; }
 rm -rf "$tmp_dir"
 XRAY_BIN=/usr/local/bin/xray
 log "已安装并校验 Xray 核心版本 26.11.9（SHA256 匹配）"
}
resolve_xray(){
 if [[ -z "$XRAY_BIN" ]]; then
   XRAY_BIN="$(command -v xray || true)"
   [[ -n "$XRAY_BIN" ]] || [[ ! -x /usr/local/bin/xray ]] || XRAY_BIN=/usr/local/bin/xray
   if [[ -z "$XRAY_BIN" ]]; then
     install_xray_core
   fi
 fi
 [[ "$XRAY_BIN" == /* && -x "$XRAY_BIN" ]] || die "XRAY_BIN 指定的路径不存在或不可执行"
}
ensure_system_dependencies(){
 local missing=0 x
 for x in ip python3 curl systemctl install mktemp awk sed grep cut chmod chown cp mv \
          unzip sha256sum find sort head; do
   command -v "$x" >/dev/null 2>&1 || missing=1
 done
 (( missing == 0 )) && return 0
 need_root
 command -v apt-get >/dev/null 2>&1 || die "缺少系统依赖，且当前系统不支持 apt-get 自动安装；请使用 Debian/Ubuntu 或手动安装依赖"
 log "正在通过 apt 安装 XrayH 所需系统依赖"
 apt-get update || die "apt 软件索引更新失败"
 DEBIAN_FRONTEND=noninteractive apt-get install -y \
   iproute2 python3 curl unzip ca-certificates coreutils gawk sed grep findutils util-linux systemd \
   || die "系统依赖安装失败"
 for x in ip python3 curl systemctl install mktemp awk sed grep cut chmod chown cp mv \
          unzip sha256sum find sort head; do
   command -v "$x" >/dev/null 2>&1 || die "依赖安装后仍缺少命令：$x"
 done
}
validate_protocols(){
 local item existing
 VALID_PROTOCOLS=()
 IFS=',' read -r -a requested_protocols <<< "$PROTOCOLS"
 (("${#requested_protocols[@]}" > 0)) || die "PROTOCOLS 不能为空"
 for item in "${requested_protocols[@]}"; do
   item="${item//[[:space:]]/}"
   [[ -n "$item" ]] || die "PROTOCOLS 包含空协议项"
   case "$item" in socks|http|vmess) ;; *) die "不支持的协议：$item（仅支持 socks,http,vmess）" ;; esac
   for existing in "${VALID_PROTOCOLS[@]}"; do [[ "$existing" == "$item" ]] && die "PROTOCOLS 不应重复：$item"; done
   VALID_PROTOCOLS+=("$item")
 done
 PROTOCOL="${VALID_PROTOCOLS[0]}"
}
valid_port(){
 [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1024 && 10#$1 <= 65535))
}
is_global4(){
 python3 - "$1" <<'PY'
import ipaddress,sys
try:
 a=ipaddress.ip_address(sys.argv[1]); assert a.version==4 and a.is_global
except Exception: sys.exit(1)
PY
}
discover_public_ipv4(){
 local found
 found="$(curl -4fsS --connect-timeout 4 --max-time 8 https://api.ipify.org 2>/dev/null || true)"
 if is_global4 "$found"; then printf '%s' "$found"; return 0; fi
 return 1
}
discover_ipv6(){
 local line addr
 CANDIDATES=()
 while IFS= read -r line; do
   addr="$(awk '{print $4}' <<<"$line" | cut -d/ -f1)"
   [[ "$line" == *" tentative "* || "$line" == *" dadfailed "* || "$line" == *" deprecated "* || "$line" == *" temporary "* ]] && continue
   python3 - "$addr" <<'PY' >/dev/null 2>&1 || continue
import ipaddress,sys
a=ipaddress.ip_address(sys.argv[1])
assert a.version==6 and a.is_global and not a.is_multicast and not a.is_link_local and not a.is_loopback and not a.is_unspecified
PY
   CANDIDATES+=("$addr")
 done < <(ip -o -6 addr show scope global 2>/dev/null || true)
 # Deduplicate while preserving kernel enumeration order.
 mapfile -t CANDIDATES < <(printf '%s\n' "${CANDIDATES[@]}" | awk 'NF && !seen[$0]++')
}
validate_probe_settings(){
 [[ "$MAX_INSTANCES" =~ ^[1-9][0-9]*$ ]] || die "MAX_INSTANCES 必须为正整数"
 [[ "$IPV6_PROBE_JOBS" =~ ^[1-9][0-9]*$ ]] && (( 10#$IPV6_PROBE_JOBS <= 64 )) || die "IPV6_PROBE_JOBS 必须为 1-64"
 [[ "$IPV6_PROBE_CONNECT_TIMEOUT" =~ ^[1-9][0-9]*$ ]] && (( 10#$IPV6_PROBE_CONNECT_TIMEOUT <= 10 )) || die "IPV6_PROBE_CONNECT_TIMEOUT 必须为 1-10 秒"
 [[ "$IPV6_PROBE_TIMEOUT" =~ ^[1-9][0-9]*$ ]] && (( 10#$IPV6_PROBE_TIMEOUT <= 20 )) || die "IPV6_PROBE_TIMEOUT 必须为 1-20 秒"
 (( 10#$IPV6_PROBE_CONNECT_TIMEOUT < 10#$IPV6_PROBE_TIMEOUT )) || die "IPV6_PROBE_TIMEOUT 必须大于连接超时"
 [[ "$IPV6_PROBE_TOTAL_TIMEOUT" =~ ^[1-9][0-9]*$ ]] && (( 10#$IPV6_PROBE_TOTAL_TIMEOUT <= 120 )) || die "IPV6_PROBE_TOTAL_TIMEOUT 必须为 1-120 秒"
}
validate_egress_pool(){
 VALIDATED=()
 local probe_output status addr reason
 (("${#CANDIDATES[@]}" > 0)) || die "没有发现公网 IPv6 地址"
 validate_probe_settings
 log "并发验证 IPv6 出口：${#CANDIDATES[@]} 个（并发 ${IPV6_PROBE_JOBS}，单地址超时 ${IPV6_PROBE_TIMEOUT}s，总等待上限 ${IPV6_PROBE_TOTAL_TIMEOUT}s）"
 probe_output="$(python3 - "$IPV6_PROBE_JOBS" "$IPV6_PROBE_CONNECT_TIMEOUT" "$IPV6_PROBE_TIMEOUT" "$IPV6_PROBE_TOTAL_TIMEOUT" "${CANDIDATES[@]}" <<'PY'
import concurrent.futures
import ipaddress
import subprocess
import sys
import time

jobs, connect_timeout, probe_timeout, total_timeout = map(int, sys.argv[1:5])
addresses = sys.argv[5:]
target = "2606:4700:4700::1111"

def probe(addr):
    try:
        route = subprocess.run(
            ["ip", "-6", "route", "get", target, "from", addr],
            capture_output=True, text=True, timeout=2, check=False)
    except subprocess.TimeoutExpired:
        return False, "路由查询超时"
    if route.returncode != 0 or "unreachable" in route.stdout.lower():
        return False, "没有可用 IPv6 路由"
    try:
        result = subprocess.run(
            ["curl", "-6fsS", "--noproxy", "*", "--interface", addr,
             "--connect-timeout", str(connect_timeout),
             "--max-time", str(probe_timeout), "--retry", "0",
             "https://api64.ipify.org"],
            capture_output=True, text=True, timeout=probe_timeout + 1,
            check=False)
    except subprocess.TimeoutExpired:
        return False, "公网出口检测超时"
    if result.returncode != 0:
        return False, "公网出口连接失败"
    try:
        observed = ipaddress.ip_address(result.stdout.strip())
        expected = ipaddress.ip_address(addr)
    except ValueError:
        return False, "公网出口返回无效地址"
    if observed != expected:
        return False, "公网出口地址不匹配"
    return True, ""

executor = concurrent.futures.ThreadPoolExecutor(max_workers=jobs)
future_to_addr = {executor.submit(probe, addr): addr for addr in addresses}
pending = set(future_to_addr)
results = {}
deadline = time.monotonic() + total_timeout
completed = 0
timed_out = False
while pending:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        timed_out = True
        break
    done, pending = concurrent.futures.wait(
        pending, timeout=remaining,
        return_when=concurrent.futures.FIRST_COMPLETED)
    if not done:
        timed_out = True
        break
    for future in done:
        addr = future_to_addr[future]
        try:
            results[addr] = future.result()
        except Exception:
            results[addr] = (False, "检测进程异常")
        completed += 1
    good = sum(1 for ok, _ in results.values() if ok)
    print(f"[XrayH-batch] IPv6 探测进度：{completed}/{len(addresses)}（成功 {good}，失败 {completed-good}）",
          file=sys.stderr, flush=True)

if timed_out:
    for future in pending:
        addr = future_to_addr[future]
        results[addr] = (False, "达到本轮总检测等待上限")
        future.cancel()
    executor.shutdown(wait=False, cancel_futures=True)
else:
    executor.shutdown(wait=True)

for addr in addresses:
    ok, reason = results.get(addr, (False, "未完成检测"))
    if ok:
        print(f"OK\t{addr}")
    else:
        print(f"FAIL\t{addr}\t{reason}")
PY
)" || die "IPv6 并发检测器执行失败"
 while IFS=$'\t' read -r status addr reason; do
   [[ -n "$addr" ]] || continue
   if [[ "$status" == OK ]]; then
     VALIDATED+=("$addr")
     log "IPv6 可用：$addr"
   else
     log "跳过 $addr：${reason:-检测失败}"
   fi
 done <<< "$probe_output"
 if (("${#VALIDATED[@]}" > MAX_INSTANCES)); then
   VALIDATED=("${VALIDATED[@]:0:MAX_INSTANCES}")
   log "达到 MAX_INSTANCES=$MAX_INSTANCES 上限"
 fi
 (( ${#VALIDATED[@]} > 0 )) || die "没有通过路由及真实公网出口验证的 IPv6 地址"
 (( 10#$PORT_BASE + ${#VALIDATED[@]} * ${#VALID_PROTOCOLS[@]} - 1 <= 65535 )) || die "IPv6 与协议组合数量超出 TCP 端口范围"
}
scan(){
 discover_ipv6
 log "网卡发现公网 IPv6：${#CANDIDATES[@]} 个"
 validate_egress_pool
 printf '\n%-5s %-40s %-8s %-8s %s\n' "序号" "IPv6 出口" "协议" "端口" "客户端入口"
 local i=0 addr port
 for addr in "${VALIDATED[@]}"; do
    local proto_index=0 proto
    for proto in "${VALID_PROTOCOLS[@]}"; do
      port=$((10#$PORT_BASE+i* ${#VALID_PROTOCOLS[@]} + proto_index))
      printf '%-5s %-40s %-8s %-8s %s:%s\n' $((i* ${#VALID_PROTOCOLS[@]}+proto_index+1)) "$addr" "$proto" "$port" "$PUBLIC_IPV4" "$port"
      ((proto_index+=1))
    done
    ((i+=1))
 done
}
generate_config(){
 (("${#VALID_PROTOCOLS[@]}" > 0)) || validate_protocols
 python3 - "$CONFIG_FILE" "$LISTEN_IPV4" "$PORT_BASE" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$USERNAME" "$PASSWORD" "$UUID" "$EGRESS_STRATEGY" "$LOG_DIR" "${VALIDATED[@]}" <<'PY'
import json,sys
path,listen,base,protocols,user,password,vmess_uuid,strategy,log_dir,*addresses=sys.argv[1:]
base=int(base); protocols=protocols.split(',')
inbounds=[]; outbounds=[]; rules=[]; state=[]; index=0
for addr in addresses:
  for proto in protocols:
    index+=1; port=base+index-1
    tag=f"ipv4-in-{index}"; out=f"ipv6-out-{index}"
    if proto=='socks':
      settings={"auth":"password","accounts":[{"user":user,"pass":password}],"udp":False}; stream={}
    elif proto=='http':
      settings={"accounts":[{"user":user,"pass":password}]}; stream={}
    elif proto=='vmess':
      settings={"clients":[{"id":vmess_uuid,"alterId":0}]}; stream={"network":"tcp"}
    else: raise SystemExit(f"unsupported protocol: {proto}")
    inbound={"listen":listen,"port":port,"protocol":proto,"tag":tag,"settings":settings}
    if stream: inbound["streamSettings"]=stream
    inbounds.append(inbound)
    outbounds.append({"protocol":"freedom","tag":out,"sendThrough":addr,
                      "streamSettings":{"sockopt":{"domainStrategy":strategy}}})
    rules.append({"type":"field","inboundTag":[tag],"outboundTag":out})
    state.append({"index":index,"ipv6":addr,"port":port,"protocol":proto})
config={"log":{"loglevel":"warning","access":f"{log_dir}/access.log",
               "error":f"{log_dir}/error.log"},
        "inbounds":inbounds,"outbounds":outbounds,"routing":{"rules":rules}}
with open(path,"w",encoding="utf-8") as f: json.dump(config,f,ensure_ascii=False,indent=2)
with open(path+".instances","w",encoding="utf-8") as f:
    for x in state: f.write(f'{x["index"]}\t{x["ipv6"]}\t{x["port"]}\t{x["protocol"]}\n')
PY
}
generate_client_configs(){
 (("${#VALID_PROTOCOLS[@]}" > 0)) || validate_protocols
 local output_dir="$1"
 python3 - "$output_dir" "$PUBLIC_IPV4" "$PORT_BASE" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$USERNAME" "$PASSWORD" "$UUID" "${#VALIDATED[@]}" <<'PY'
import json,os,sys
out_dir,server,base,protocols,user,password,vmess_uuid,count=sys.argv[1:]
base=int(base); protocols=protocols.split(','); count=int(count)
os.makedirs(out_dir,mode=0o700,exist_ok=True)
def make_outbound(proto,port,index):
    tag=f"proxy-out-{index}"
    if proto in ('socks','http'):
        return {"protocol":proto,"tag":tag,"settings":{"servers":[
            {"address":server,"port":port,"users":[{"user":user,"pass":password}]}]}}
    if proto=='vmess':
        return {"protocol":"vmess","tag":tag,"settings":{"vnext":[
            {"address":server,"port":port,"users":[{"id":vmess_uuid,"alterId":0,"security":"auto"}]}]},
            "streamSettings":{"network":"tcp"}}
    raise ValueError(proto)
all_inbounds=[]; all_outbounds=[]; all_rules=[]; index=0
for addr_index in range(count):
  for proto in protocols:
    index+=1; port=base+index-1; local_port=10799+index
    tag=f"proxy-out-{index}"; inbound_tag=f"local-socks-{index}"
    client={"log":{"loglevel":"warning"},
      "inbounds":[{"listen":"127.0.0.1","port":local_port,"protocol":"socks",
        "settings":{"auth":"noauth","udp":True},"tag":inbound_tag}],
      "outbounds":[make_outbound(proto,port,index),{"protocol":"freedom","tag":"direct"}],
      "routing":{"rules":[{"type":"field","inboundTag":[inbound_tag],"outboundTag":tag}]}}
    path=os.path.join(out_dir,"client-%03d.json"%index)
    with open(path,"w",encoding="utf-8") as f: json.dump(client,f,ensure_ascii=False,indent=2)
    os.chmod(path,0o600)
    all_inbounds.extend(client["inbounds"]); all_outbounds.append(client["outbounds"][0])
    all_rules.extend(client["routing"]["rules"])
combined={"log":{"loglevel":"warning"},"inbounds":all_inbounds,
          "outbounds":all_outbounds+[{"protocol":"freedom","tag":"direct"}],
          "routing":{"rules":all_rules}}
combined_path=os.path.join(out_dir,"client-all.json")
with open(combined_path,"w",encoding="utf-8") as f: json.dump(combined,f,ensure_ascii=False,indent=2)
os.chmod(combined_path,0o600)
PY
}
preflight_install(){
 need_root
 deps
 resolve_xray
validate_protocols
 valid_port "$PORT_BASE" || die "PORT_BASE 必须在 1024-65535"
 [[ "$EGRESS_STRATEGY" == ForceIPv6 || "$EGRESS_STRATEGY" == UseIPv6 ]] || die "EGRESS_STRATEGY 无效"
 [[ "$MAX_INSTANCES" =~ ^[1-9][0-9]*$ ]] || die "MAX_INSTANCES 必须为正整数"
 if [[ -z "$PUBLIC_IPV4" ]]; then PUBLIC_IPV4="$(discover_public_ipv4 || true)"; fi
 is_global4 "$PUBLIC_IPV4" || die "无法确定公网 IPv4；请设置 PUBLIC_IPV4"
 if [[ -z "$LISTEN_IPV4" ]]; then
   LISTEN_IPV4="$(ip -o -4 addr show scope global | awk 'NR==1{split($4,a,"/");print a[1]}')"
 fi
 [[ -n "$LISTEN_IPV4" ]] || die "无法确定本机 IPv4；NAT 环境请设置 LISTEN_IPV4"
 ip -o -4 addr show | awk '{split($4,a,"/");print a[1]}' | grep -Fxq "$LISTEN_IPV4" || die "LISTEN_IPV4 不是本机地址"
 [[ -n "$USERNAME" ]] || USERNAME="xrayh$(python3 -c 'import secrets;print(secrets.token_hex(4))')"
[[ -n "$PASSWORD" ]] || PASSWORD="$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))')"
 [[ -n "$UUID" ]] || UUID="$(python3 -c 'import uuid;print(uuid.uuid4())')"
}
discover_pool(){
 discover_ipv6
 log "开始验证每个 IPv6 的独立出口"
 validate_egress_pool
 (( 10#$PORT_BASE + ${#VALIDATED[@]} * ${#VALID_PROTOCOLS[@]} - 1 <= 65535 )) || die "IPv6 与协议组合数量超出 TCP 端口范围"
}
snapshot_deployment(){
 local backup_dir="$1"
 [[ -f "$CONFIG_DIR/config.json" ]] && cp -a "$CONFIG_DIR/config.json" "$backup_dir/config.json"
 [[ -d "$CLIENT_CONFIG_DIR" ]] && cp -a "$CLIENT_CONFIG_DIR" "$backup_dir/clients"
 [[ -f "$STATE_FILE" ]] && cp -a "$STATE_FILE" "$backup_dir/instances.tsv"
 [[ -f "$SERVICE_FILE" ]] && cp -a "$SERVICE_FILE" "$backup_dir/service"
}
restore_deployment(){
 local backup_dir="$1" had_unit="$2"
 systemctl stop xrayH-ipv6-batch.service >/dev/null 2>&1 || true
 if [[ -f "$backup_dir/config.json" ]]; then cp -a "$backup_dir/config.json" "$CONFIG_DIR/config.json"; else rm -f "$CONFIG_DIR/config.json"; fi
 rm -rf "$CLIENT_CONFIG_DIR"
 [[ -d "$backup_dir/clients" ]] && cp -a "$backup_dir/clients" "$CLIENT_CONFIG_DIR"
 if [[ -f "$backup_dir/instances.tsv" ]]; then cp -a "$backup_dir/instances.tsv" "$STATE_FILE"; else rm -f "$STATE_FILE"; fi
 if [[ -f "$backup_dir/service" ]]; then cp -a "$backup_dir/service" "$SERVICE_FILE"; else rm -f "$SERVICE_FILE"; fi
 systemctl daemon-reload || true
 if (( had_unit )); then
   if (( OLD_ENABLED )); then systemctl enable xrayH-ipv6-batch.service >/dev/null 2>&1 || true
   else systemctl disable xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
   if (( OLD_ACTIVE )); then systemctl restart xrayH-ipv6-batch.service || true
   else systemctl stop xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
 else systemctl disable xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
}
activate_deployment(){
 local stage_dir="$1" config_tmp="$CONFIG_DIR/.config.new.${BASHPID}" state_tmp="$CONFIG_DIR/.instances.new.${BASHPID}" unit_tmp="$SERVICE_FILE.tmp.${BASHPID}" clients_tmp="$CONFIG_DIR/.clients.new.${BASHPID}"
 install -o root -g nogroup -m 0640 "$stage_dir/config.json" "$config_tmp" || return 1
 install -o root -g root -m 0600 "$stage_dir/config.json.instances" "$state_tmp" || return 1
 install -d -o root -g root -m 0700 "$clients_tmp" || return 1
 cp -a "$stage_dir/clients/." "$clients_tmp/" || return 1
 chmod 0700 "$clients_tmp" || return 1
 cat > "$unit_tmp" <<UNIT || return 1
[Unit]
Description=XrayH IPv4 ingress to automatic IPv6 pool
Wants=network-online.target
After=network-online.target
[Service]
Type=simple
User=nobody
Group=nogroup
ExecStart=$XRAY_BIN run -config $CONFIG_DIR/config.json
Restart=on-failure
RestartSec=3
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=$LOG_DIR
[Install]
WantedBy=multi-user.target
UNIT
 chmod 0644 "$unit_tmp" || return 1
 mv -f "$config_tmp" "$CONFIG_DIR/config.json" || return 1
 mv -f "$state_tmp" "$STATE_FILE" || return 1
 rm -rf "$CLIENT_CONFIG_DIR.old.${BASHPID}"
 if [[ -d "$CLIENT_CONFIG_DIR" ]]; then mv "$CLIENT_CONFIG_DIR" "$CLIENT_CONFIG_DIR.old.${BASHPID}" || return 1; fi
 mv "$clients_tmp" "$CLIENT_CONFIG_DIR" || return 1
 rm -rf "$CLIENT_CONFIG_DIR.old.${BASHPID}"
 mv -f "$unit_tmp" "$SERVICE_FILE" || return 1
 systemctl daemon-reload || return 1
 systemctl enable xrayH-ipv6-batch.service || return 1
 systemctl restart xrayH-ipv6-batch.service || return 1
 systemctl is-active --quiet xrayH-ipv6-batch.service || return 1
 "$XRAY_BIN" run -test -config "$CONFIG_DIR/config.json" || return 1
}
show_plan(){
  local i=0 addr port proto proto_index
  printf '公网 IPv4：%s\n协议：%s\n实例数量：%s\n客户端配置目录：%s\n整合客户端配置：%s/client-all.json\n' "$PUBLIC_IPV4" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$((${#VALIDATED[@]} * ${#VALID_PROTOCOLS[@]}))" "$CLIENT_CONFIG_DIR" "$CLIENT_CONFIG_DIR"
  printf '%-5s %-40s %-8s %-8s %s\n' "序号" "IPv6 出口" "协议" "端口" "客户端入口"
  for addr in "${VALIDATED[@]}"; do
    proto_index=0
    for proto in "${VALID_PROTOCOLS[@]}"; do
      port=$((10#$PORT_BASE+i* ${#VALID_PROTOCOLS[@]} + proto_index))
      printf '%-5s %-40s %-8s %-8s %s:%s\n' "$((i* ${#VALID_PROTOCOLS[@]}+proto_index+1))" "$addr" "$proto" "$port" "$PUBLIC_IPV4" "$port"
      ((proto_index+=1))
    done
    ((i+=1))
  done
}

install_all(){
 need_root
 ensure_system_dependencies
 preflight_install
 log "安全提示：SOCKS/HTTP 入站使用账号密码认证，VMess 使用 UUID 认证；这些认证均不提供传输加密，建议在主机防火墙和云安全组限制可信客户端来源 IP。安装器不会修改现有防火墙规则。"
 discover_pool
 log "生成部署计划"
 show_plan
 install -d -o root -g nogroup -m 0750 "$CONFIG_DIR"
 install -d -o nobody -g nogroup -m 0750 "$LOG_DIR"
 touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
 chown nobody:nogroup "$LOG_DIR"/*.log
 chmod 0640 "$LOG_DIR"/*.log
 local oldunit="$SERVICE_FILE"
 # EXIT traps run after function-local variables have gone out of scope under set -u.
 # Keep cleanup/rollback paths in globals so every failure path can safely restore state.
 DEPLOY_STAGE_DIR="$(mktemp -d "$CONFIG_DIR/.stage.XXXXXX")"
 DEPLOY_BACKUP_DIR="$(mktemp -d "$CONFIG_DIR/.backup.XXXXXX")"
 DEPLOY_HAD_UNIT=0
 SNAPSHOT_READY=0
 trap 'rc=$?; if (( rc != 0 && SNAPSHOT_READY == 1 )); then restore_deployment "$DEPLOY_BACKUP_DIR" "$DEPLOY_HAD_UNIT"; fi; rm -rf "$DEPLOY_STAGE_DIR" "$DEPLOY_BACKUP_DIR"; exit "$rc"' EXIT
 CONFIG_FILE="$DEPLOY_STAGE_DIR/config.json"
 generate_config
 generate_client_configs "$DEPLOY_STAGE_DIR/clients"
 "$XRAY_BIN" run -test -config "$CONFIG_FILE" || die "Xray 服务端配置校验失败；现有服务未变更"
 # Validate the combined client configuration with the same Xray core before activation.
 "$XRAY_BIN" run -test -config "$DEPLOY_STAGE_DIR/clients/client-all.json" || die "Xray 整合客户端配置校验失败；现有服务未变更"
 snapshot_deployment "$DEPLOY_BACKUP_DIR"
 SNAPSHOT_READY=1
 [[ -f "$oldunit" ]] && DEPLOY_HAD_UNIT=1
 systemctl is-enabled --quiet xrayH-ipv6-batch.service && OLD_ENABLED=1 || true
 systemctl is-active --quiet xrayH-ipv6-batch.service && OLD_ACTIVE=1 || true
 activate_deployment "$DEPLOY_STAGE_DIR" || die "部署或健康检查失败；正在回滚配置、客户端文件、状态文件和 systemd unit"
 trap - EXIT
 rm -rf "$DEPLOY_STAGE_DIR" "$DEPLOY_BACKUP_DIR"
 CONFIG_FILE="$CONFIG_DIR/config.json"
 local i=0 addr port proto
 printf '\n部署完成：\n'
 printf '公网 IPv4 入口：%s\n协议：%s\nSOCKS/HTTP 账号：%s\nSOCKS/HTTP 密码：%s\nVMess UUID：%s\n客户端配置目录：%s\n整合客户端配置：%s/client-all.json\n' "$PUBLIC_IPV4" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$USERNAME" "$PASSWORD" "$UUID" "$CLIENT_CONFIG_DIR" "$CLIENT_CONFIG_DIR"
 printf '%-5s %-40s %-8s %-8s %s\n' "序号" "IPv6 出口" "协议" "端口" "代理入口"
 while IFS=$'\t' read -r i addr port proto; do
   printf '%-5s %-40s %-8s %-8s %s:%s  客户端配置：%s/client-%03d.json\n' "$i" "$addr" "$proto" "$port" "$PUBLIC_IPV4" "$port" "$CLIENT_CONFIG_DIR" "$i"
 done < "$STATE_FILE"
 log "部署及服务健康检查通过；已启用开机启动"
}

rotate_credentials(){
  need_root
  local selection="${1:-all}"
  [[ -s "$CONFIG_FILE" && -s "$STATE_FILE" && -d "$CLIENT_CONFIG_DIR" ]] || { log "未找到完整部署配置；请先完成安装"; return 1; }
  resolve_xray
  local stage backup had_unit=0 file
  stage="$(mktemp -d "$CONFIG_DIR/.rotate-stage.XXXXXX")" || die "无法创建认证轮换暂存目录"
  backup="$(mktemp -d "$CONFIG_DIR/.rotate-backup.XXXXXX")" || { rm -rf "$stage"; die "无法创建认证轮换备份目录"; }
  if ! cp -a "$CONFIG_FILE" "$stage/config.json" ||
     ! cp -a "$STATE_FILE" "$stage/config.json.instances" ||
     ! install -d -m 0700 "$stage/clients" ||
     ! cp -a "$CLIENT_CONFIG_DIR/." "$stage/clients/"; then
    rm -rf "$stage" "$backup"; log "暂存现有配置失败，未修改运行服务"; return 1
  fi
  if ! python3 - "$stage/config.json" "$stage/config.json.instances" "$stage/clients" "$selection" "$stage/credentials.txt" <<'PY'
import json, os, secrets, sys, uuid
server_path, state_path, clients_dir, selection, credentials_path = sys.argv[1:]
valid = {"socks", "http", "vmess"}
rows=[]
seen=set()
with open(state_path, encoding="utf-8") as f:
    for line in f:
        cols=line.rstrip("\n").split("\t")
        if len(cols)!=4: raise ValueError("instances.tsv 格式无效")
        index, ipv6, port, proto = int(cols[0]), cols[1], int(cols[2]), cols[3]
        if index < 1 or proto not in valid or index in seen: raise ValueError("instances.tsv 存在无效或重复实例")
        seen.add(index); rows.append((index, ipv6, port, proto))
if not rows: raise ValueError("instances.tsv 没有实例")
if selection == "all":
    selected=rows
elif selection in valid:
    selected=[r for r in rows if r[3]==selection]
elif selection.isdigit() and int(selection)>0:
    selected=[r for r in rows if r[0]==int(selection)]
else:
    raise ValueError("选择无效；请使用 all、socks、http、vmess 或实例序号")
if not selected: raise ValueError("所选协议或实例不存在")
with open(server_path, encoding="utf-8") as f: server=json.load(f)
inbounds=server.get("inbounds")
if not isinstance(inbounds,list): raise ValueError("服务端 inbounds 结构无效")
rotated={}
for index, ipv6, port, proto in selected:
    matches=[x for x in inbounds if x.get("port")==port and x.get("protocol")==proto]
    if len(matches)!=1: raise ValueError(f"实例 {index} 无法唯一匹配服务端入站")
    settings=matches[0].get("settings",{})
    if proto in ("socks","http"):
        accounts=settings.get("accounts")
        if not isinstance(accounts,list) or not accounts: raise ValueError(f"实例 {index} 缺少账号")
        cred={"username":"xrayh"+secrets.token_hex(6),"password":secrets.token_urlsafe(32)}
        for account in accounts:
            if not isinstance(account,dict): raise ValueError(f"实例 {index} 账号结构无效")
            account["user"]=cred["username"]; account["pass"]=cred["password"]
    else:
        users=settings.get("clients")
        if not isinstance(users,list) or not users: raise ValueError(f"实例 {index} 缺少 VMess 客户端")
        cred={"uuid":str(uuid.uuid4())}
        for user in users:
            if not isinstance(user,dict): raise ValueError(f"实例 {index} VMess 用户结构无效")
            user["id"]=cred["uuid"]
    rotated[index]=(proto,cred)
with open(server_path,"w",encoding="utf-8") as f: json.dump(server,f,ensure_ascii=False,indent=2); f.write("\n")
all_path=os.path.join(clients_dir,"client-all.json")
if os.path.islink(all_path) or not os.path.isfile(all_path): raise ValueError("client-all.json 缺失或不安全")
with open(all_path,encoding="utf-8") as f: combined=json.load(f)
combined_out=combined.get("outbounds")
if not isinstance(combined_out,list): raise ValueError("client-all.json outbounds 结构无效")
def update_outbound(out, proto, cred, index, filename):
    if out.get("protocol") != proto: raise ValueError(f"{filename}: 实例 {index} 客户端协议不匹配")
    settings=out.get("settings",{})
    if proto in ("socks","http"):
        servers=settings.get("servers")
        if not isinstance(servers,list) or not servers: raise ValueError(f"{filename}: 实例 {index} 缺少服务器配置")
        for srv in servers:
            users=srv.get("users")
            if not isinstance(users,list) or not users: raise ValueError(f"{filename}: 实例 {index} 缺少客户端账号")
            for user in users:
                user["user"]=cred["username"]; user["pass"]=cred["password"]
    else:
        vnext=settings.get("vnext")
        if not isinstance(vnext,list) or not vnext: raise ValueError(f"{filename}: 实例 {index} 缺少 VMess vnext")
        for endpoint in vnext:
            users=endpoint.get("users")
            if not isinstance(users,list) or not users: raise ValueError(f"{filename}: 实例 {index} 缺少 VMess 用户")
            for user in users: user["id"]=cred["uuid"]
def write_json_atomic(path, data):
    tmp=path+f".new.{os.getpid()}"
    fd=os.open(tmp,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600)
    try:
        with os.fdopen(fd,"w",encoding="utf-8") as f:
            json.dump(data,f,ensure_ascii=False,indent=2); f.write("\n")
            f.flush(); os.fsync(f.fileno())
        os.replace(tmp,path); os.chmod(path,0o600)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
for index,(proto,cred) in rotated.items():
    name=f"client-{index:03d}.json"
    path=os.path.join(clients_dir,name)
    if os.path.islink(path) or not os.path.isfile(path): raise ValueError(f"{name} 缺失或不安全")
    with open(path,encoding="utf-8") as f: cfg=json.load(f)
    outs=cfg.get("outbounds")
    if not isinstance(outs,list): raise ValueError(f"{name} outbounds 结构无效")
    matches=[x for x in outs if x.get("tag")==f"proxy-out-{index}"]
    if len(matches)!=1: raise ValueError(f"{name} 缺少唯一 proxy-out-{index}")
    update_outbound(matches[0],proto,cred,index,name)
    write_json_atomic(path,cfg)
    all_matches=[x for x in combined_out if x.get("tag")==f"proxy-out-{index}"]
    if len(all_matches)!=1: raise ValueError(f"client-all.json 缺少唯一 proxy-out-{index}")
    update_outbound(all_matches[0],proto,cred,index,"client-all.json")
write_json_atomic(all_path,combined)
os.chmod(clients_dir,0o700)
with open(credentials_path,"w",encoding="utf-8") as f:
    for index,(proto,cred) in rotated.items():
        f.write(f"instance={index} protocol={proto}\n")
        for key,value in cred.items(): f.write(f"{key}={value}\n")
os.chmod(credentials_path,0o600)
PY
  then
    rm -rf "$stage" "$backup"; log "定向认证配置生成失败，现有服务未变更"; return 1
  fi
  if ! "$XRAY_BIN" run -test -config "$stage/config.json"; then
    rm -rf "$stage" "$backup"; log "Xray 服务端暂存配置验证失败，现有服务未变更"; return 1
  fi
  for file in "$stage"/clients/client-*.json "$stage/clients/client-all.json"; do
    [[ -f "$file" ]] || continue
    if ! "$XRAY_BIN" run -test -config "$file"; then
      rm -rf "$stage" "$backup"; log "Xray 客户端暂存配置验证失败：$(basename "$file")；现有服务未变更"; return 1
    fi
  done
  snapshot_deployment "$backup"
  [[ -f "$SERVICE_FILE" ]] && had_unit=1
  OLD_ENABLED=0; OLD_ACTIVE=0
  systemctl is-enabled --quiet xrayH-ipv6-batch.service && OLD_ENABLED=1 || true
  systemctl is-active --quiet xrayH-ipv6-batch.service && OLD_ACTIVE=1 || true
  if ! activate_deployment "$stage"; then
    restore_deployment "$backup" "$had_unit"; rm -rf "$stage" "$backup"
    log "认证切换或服务健康检查失败，已恢复旧配置"; return 1
  fi
  printf "\n以下凭据仅显示本次选中的实例，请立即保存：\n"
  cat "$stage/credentials.txt"
  rm -rf "$stage" "$backup"
  log "选中实例的服务端、独立客户端和 client-all.json 已同步更新"
}

credentials_menu(){
  need_root
  while true; do
    printf '\n========== XrayH 凭据管理 ==========\n'
    printf '  1. 轮换全部实例\n'
    printf '  2. 按 SOCKS 协议轮换\n'
    printf '  3. 按 HTTP 协议轮换\n'
    printf '  4. 按 VMess 协议轮换\n'
    printf '  5. 指定实例序号轮换\n'
    printf '  0. 返回主菜单\n'
    read -r -p '请选择: ' choice || return 0
    case "$choice" in
      1) rotate_credentials all ;;
      2) rotate_credentials socks ;;
      3) rotate_credentials http ;;
      4) rotate_credentials vmess ;;
      5)
        printf '\n当前实例列表：\n'
        if [[ -f "$STATE_FILE" ]]; then
          while IFS=$'\t' read -r index ipv6 port proto; do
            printf '  #%s  %-6s  %s:%s  -> %s\n' "$index" "$proto" "${PUBLIC_IPV4:-公网IPv4}" "$port" "$ipv6"
          done < "$STATE_FILE"
        fi
        read -r -p '输入实例序号: ' instance || return 0
        rotate_credentials "$instance"
        ;;
      0) return 0 ;;
      *) log "无效选项" ;;
    esac
  done
}

status(){
 if [[ -f "$STATE_FILE" ]]; then
   printf 'IPv4 入口配置及 IPv6 分配：\n'
   while IFS=$'\t' read -r i addr port proto; do printf '%s  %s  protocol=%s  port=%s\n' "$i" "$addr" "$proto" "$port"; done < "$STATE_FILE"
   [[ ! -f "$CLIENT_CONFIG_DIR/client-all.json" ]] || printf '整合客户端配置：%s/client-all.json\n' "$CLIENT_CONFIG_DIR"
 else log "尚无部署状态文件"; fi
 systemctl --no-pager --full status xrayH-ipv6-batch.service 2>&1 | sed -n '1,18p' || true
}

service_menu(){
  need_root
  while true; do
    printf '\n========== XrayH 服务管理 ==========\n'
    printf '  1. 启动服务\n  2. 停止服务\n  3. 重启服务\n  4. 查看服务状态\n  0. 返回主菜单\n'
    read -r -p '请选择: ' choice || return 0
    case "$choice" in
      1) systemctl start xrayH-ipv6-batch.service ;;
      2) systemctl stop xrayH-ipv6-batch.service ;;
      3) systemctl restart xrayH-ipv6-batch.service ;;
      4) systemctl --no-pager --full status xrayH-ipv6-batch.service || true ;;
      0) return 0 ;;
      *) log "无效选项" ;;
    esac
  done
}

regenerate_client_configs(){
  need_root
  [[ -s "$CONFIG_FILE" && -s "$STATE_FILE" && -d "$CLIENT_CONFIG_DIR" ]] || { log "当前没有完整客户端配置，无法重新生成"; return 1; }
  resolve_xray
  local stage backup file
  stage="$(mktemp -d "$CONFIG_DIR/.clients-stage.XXXXXX")" || die "无法创建客户端暂存目录"
  backup="$CONFIG_DIR/.clients-backup.$-$RANDOM"
  [[ ! -e "$backup" ]] || { rm -rf "$stage"; die "客户端备份路径已存在：$backup"; }
  if ! python3 - "$CONFIG_FILE" "$STATE_FILE" "$CLIENT_CONFIG_DIR" "$stage" <<'PY'
import json, os, sys
server_path, state_path, old_dir, stage = sys.argv[1:]
with open(server_path, encoding="utf-8") as f: server=json.load(f)
inbounds=server.get("inbounds", [])
rows=[]
with open(state_path, encoding="utf-8") as f:
    for line in f:
        cols=line.rstrip("\n").split("\t")
        if len(cols)!=4: raise ValueError("instances.tsv 格式无效")
        rows.append((int(cols[0]), cols[1], int(cols[2]), cols[3]))
if not rows: raise ValueError("instances.tsv 没有实例")
combined_inbounds=[]; combined_outbounds=[]; combined_rules=[]; seen_ports=set()
for index, ipv6, port, proto in rows:
    if proto not in ("socks","http","vmess"): raise ValueError(f"实例 {index} 协议不支持")
    matches=[x for x in inbounds if x.get("port")==port and x.get("protocol")==proto]
    if len(matches)!=1: raise ValueError(f"实例 {index} 无法唯一匹配服务端入站")
    inbound=matches[0]; settings=inbound.get("settings", {})
    old_path=os.path.join(old_dir, f"client-{index:03d}.json")
    if os.path.islink(old_path) or not os.path.isfile(old_path): raise ValueError(f"缺少安全的原客户端配置：client-{index:03d}.json")
    with open(old_path, encoding="utf-8") as f: client=json.load(f)
    client_inbounds=client.get("inbounds"); client_outbounds=client.get("outbounds"); client_rules=client.get("routing", {}).get("rules")
    if not isinstance(client_inbounds,list) or not client_inbounds or not isinstance(client_outbounds,list) or not client_outbounds or not isinstance(client_rules,list):
        raise ValueError(f"客户端配置结构无效：client-{index:03d}.json")
    proxy=next((x for x in client_outbounds if x.get("tag")==f"proxy-out-{index}"), None)
    if proxy is None: raise ValueError(f"客户端缺少 proxy-out-{index}")
    old_settings=proxy.get("settings", {})
    if proto in ("socks","http"):
        servers=old_settings.get("servers", []); address=servers[0].get("address") if servers else None
        accounts=settings.get("accounts")
        if not address or not isinstance(accounts,list) or not accounts: raise ValueError(f"实例 {index} 缺少入口地址或账号")
        users=[{"user":a["user"],"pass":a["pass"]} for a in accounts if "user" in a and "pass" in a]
        if not users: raise ValueError(f"实例 {index} 的账号字段不完整")
        proxy["protocol"]=proto; proxy["settings"]={"servers":[{"address":address,"port":port,"users":users}]}; proxy.pop("streamSettings",None)
    else:
        vnext=old_settings.get("vnext", []); address=vnext[0].get("address") if vnext else None
        clients=settings.get("clients")
        if not address or not isinstance(clients,list) or not clients: raise ValueError(f"实例 {index} 缺少入口地址或 VMess 客户端")
        users=[{"id":c["id"],"alterId":c.get("alterId",0),"security":"auto"} for c in clients if "id" in c]
        if not users: raise ValueError(f"实例 {index} 的 VMess UUID 缺失")
        proxy["protocol"]="vmess"; proxy["settings"]={"vnext":[{"address":address,"port":port,"users":users}]}
        proxy["streamSettings"]={"network":inbound.get("streamSettings",{}).get("network","tcp")}
    path=os.path.join(stage,f"client-{index:03d}.json")
    with open(path,"w",encoding="utf-8") as f: json.dump(client,f,ensure_ascii=False,indent=2); f.write("\n")
    os.chmod(path,0o600)
    combined_inbounds.extend(client_inbounds); combined_outbounds.append(proxy); combined_rules.extend(client_rules)
    local_port=client_inbounds[0].get("port")
    if not isinstance(local_port,int) or local_port in seen_ports: raise ValueError("客户端本地监听端口无效或重复")
    seen_ports.add(local_port)
combined={"log":{"loglevel":"warning"},"inbounds":combined_inbounds,
          "outbounds":combined_outbounds+[{"protocol":"freedom","tag":"direct"}],
          "routing":{"rules":combined_rules}}
path=os.path.join(stage,"client-all.json")
with open(path,"w",encoding="utf-8") as f: json.dump(combined,f,ensure_ascii=False,indent=2); f.write("\n")
os.chmod(path,0o600); os.chmod(stage,0o700)
PY
  then rm -rf "$stage"; log "客户端配置重新生成失败，原配置未变更"; return 1; fi
  for file in "$stage"/client-*.json "$stage/client-all.json"; do
    [[ -f "$file" ]] || continue
    if ! "$XRAY_BIN" run -test -config "$file"; then rm -rf "$stage"; log "Xray 校验失败：$(basename "$file")；原配置未变更"; return 1; fi
  done
  if ! mv "$CLIENT_CONFIG_DIR" "$backup"; then rm -rf "$stage"; log "无法备份现有客户端目录"; return 1; fi
  if ! mv "$stage" "$CLIENT_CONFIG_DIR"; then
    mv "$backup" "$CLIENT_CONFIG_DIR" || log "严重错误：客户端目录恢复失败，备份保留在 $backup"
    rm -rf "$stage"; log "客户端目录切换失败"; return 1
  fi
  rm -rf "$backup"
  log "客户端配置已重新生成并通过 Xray 校验；服务端运行配置未修改"
}
export_client_config(){
  need_root
  [[ -d "$CLIENT_CONFIG_DIR" ]] || { log "客户端配置目录不存在"; return 1; }
  local choice source destination answer
  choice=""
  [[ $# -eq 0 ]] || choice="$1"
  if [[ -z "$choice" ]]; then
    printf '\n可导出的配置：\n'
    find "$CLIENT_CONFIG_DIR" -maxdepth 1 -type f -name 'client-*.json' ! -name 'client-all.json' -printf '%f\n' | sort
    printf 'client-all.json（全部实例）\n'
    read -r -p "输入实例序号或 all: " choice || return 0
  fi
  if [[ "$choice" == all ]]; then source="$CLIENT_CONFIG_DIR/client-all.json"
  elif [[ "$choice" =~ ^[1-9][0-9]{0,2}$ ]]; then printf -v source '%s/client-%03d.json' "$CLIENT_CONFIG_DIR" "$((10#$choice))"
  else log "输入无效"; return 1; fi
  [[ -f "$source" && ! -L "$source" ]] || { log "指定客户端配置不存在或不是普通文件"; return 1; }
  read -r -p "导出到目标文件绝对路径: " destination || return 0
  [[ "$destination" == /* && "$destination" != "/" && -d "$(dirname "$destination")" ]] || { log "目标目录不存在或路径无效"; return 1; }
  [[ ! -L "$destination" ]] || { log "拒绝覆盖符号链接"; return 1; }
  if [[ -e "$destination" ]]; then read -r -p "目标文件已存在，确认覆盖？输入 yes: " answer || return 0; [[ "$answer" == yes ]] || { log "已取消导出"; return 0; }; fi
  install -m 0600 -- "$source" "$destination" || { log "导出失败"; return 1; }
  log "配置已导出：$destination（权限 0600，包含认证信息，请妥善保管）"
}
client_config_menu(){
  need_root
  while true; do
    printf '\n========== XrayH 客户端配置管理 ==========\n'
    printf '  1. 查看实例与配置文件列表（不显示密码）\n'
    printf '  2. 重新生成全部客户端配置\n'
    printf '  3. 导出单个实例配置\n'
    printf '  4. 导出整合配置 client-all.json\n'
    printf '  0. 返回主菜单\n'
    read -r -p '请选择: ' choice || return 0
    case "$choice" in
      1) show_client_files ;;
      2) regenerate_client_configs ;;
      3) export_client_config ;;
      4) export_client_config all ;;
      0) return 0 ;;
      *) log "无效选项" ;;
    esac
  done
}

show_client_files(){
  if [[ ! -d "$CLIENT_CONFIG_DIR" ]]; then
    log "客户端配置目录不存在，请先完成安装"
    return 0
  fi
  printf '\n客户端配置文件（不显示认证内容）：\n'
  find "$CLIENT_CONFIG_DIR" -maxdepth 1 -type f \( -name 'client-*.json' -o -name 'client-all.json' \) \
    -printf '%f\t%k KB\t权限 %m\n' | sort
  printf '\n目录：%s\n' "$CLIENT_CONFIG_DIR"
}
save_manager_settings(){
 install -d -o root -g root -m 0700 "$CONFIG_DIR"
 local tmp
 tmp="$(mktemp "$CONFIG_DIR/.manager.env.XXXXXX")" || return 1
 {
   printf 'PORT_BASE=%s\n' "$PORT_BASE"
   printf 'PROTOCOLS=%s\n' "$PROTOCOLS"
   printf 'MAX_INSTANCES=%s\n' "$MAX_INSTANCES"
   printf 'IPV6_PROBE_JOBS=%s\n' "$IPV6_PROBE_JOBS"
   printf 'IPV6_PROBE_CONNECT_TIMEOUT=%s\n' "$IPV6_PROBE_CONNECT_TIMEOUT"
   printf 'IPV6_PROBE_TIMEOUT=%s\n' "$IPV6_PROBE_TIMEOUT"
   printf 'IPV6_PROBE_TOTAL_TIMEOUT=%s\n' "$IPV6_PROBE_TOTAL_TIMEOUT"
 } > "$tmp"
 chmod 0600 "$tmp" || { rm -f "$tmp"; return 1; }
 mv -f "$tmp" "$MANAGER_SETTINGS_FILE" || { rm -f "$tmp"; return 1; }
}
settings_menu(){
 need_root
 local old_port="$PORT_BASE" old_protocols="$PROTOCOLS" old_max="$MAX_INSTANCES"
 local old_jobs="$IPV6_PROBE_JOBS" old_connect="$IPV6_PROBE_CONNECT_TIMEOUT"
 local old_timeout="$IPV6_PROBE_TIMEOUT" old_total="$IPV6_PROBE_TOTAL_TIMEOUT"
 local value
 printf '\n修改下一次部署使用的参数（不会立即重建当前服务）\n'
 read -r -p "起始端口 [$PORT_BASE]: " value || { PORT_BASE="$old_port"; PROTOCOLS="$old_protocols"; MAX_INSTANCES="$old_max"; IPV6_PROBE_JOBS="$old_jobs"; IPV6_PROBE_CONNECT_TIMEOUT="$old_connect"; IPV6_PROBE_TIMEOUT="$old_timeout"; IPV6_PROBE_TOTAL_TIMEOUT="$old_total"; return 0; }
 [[ -z "$value" ]] || PORT_BASE="$value"
 read -r -p "协议列表 socks,http,vmess [$PROTOCOLS]: " value || { PORT_BASE="$old_port"; PROTOCOLS="$old_protocols"; MAX_INSTANCES="$old_max"; IPV6_PROBE_JOBS="$old_jobs"; IPV6_PROBE_CONNECT_TIMEOUT="$old_connect"; IPV6_PROBE_TIMEOUT="$old_timeout"; IPV6_PROBE_TOTAL_TIMEOUT="$old_total"; return 0; }
 [[ -z "$value" ]] || PROTOCOLS="$value"
 read -r -p "最大实例数 [$MAX_INSTANCES]: " value || { PORT_BASE="$old_port"; PROTOCOLS="$old_protocols"; MAX_INSTANCES="$old_max"; IPV6_PROBE_JOBS="$old_jobs"; IPV6_PROBE_CONNECT_TIMEOUT="$old_connect"; IPV6_PROBE_TIMEOUT="$old_timeout"; IPV6_PROBE_TOTAL_TIMEOUT="$old_total"; return 0; }
 [[ -z "$value" ]] || MAX_INSTANCES="$value"
 read -r -p "IPv6 并发数 1-64 [$IPV6_PROBE_JOBS]: " value || { PORT_BASE="$old_port"; PROTOCOLS="$old_protocols"; MAX_INSTANCES="$old_max"; IPV6_PROBE_JOBS="$old_jobs"; IPV6_PROBE_CONNECT_TIMEOUT="$old_connect"; IPV6_PROBE_TIMEOUT="$old_timeout"; IPV6_PROBE_TOTAL_TIMEOUT="$old_total"; return 0; }
 [[ -z "$value" ]] || IPV6_PROBE_JOBS="$value"
 read -r -p "连接超时秒数 [$IPV6_PROBE_CONNECT_TIMEOUT]: " value || { PORT_BASE="$old_port"; PROTOCOLS="$old_protocols"; MAX_INSTANCES="$old_max"; IPV6_PROBE_JOBS="$old_jobs"; IPV6_PROBE_CONNECT_TIMEOUT="$old_connect"; IPV6_PROBE_TIMEOUT="$old_timeout"; IPV6_PROBE_TOTAL_TIMEOUT="$old_total"; return 0; }
 [[ -z "$value" ]] || IPV6_PROBE_CONNECT_TIMEOUT="$value"
 read -r -p "单地址检测超时秒数 [$IPV6_PROBE_TIMEOUT]: " value || { PORT_BASE="$old_port"; PROTOCOLS="$old_protocols"; MAX_INSTANCES="$old_max"; IPV6_PROBE_JOBS="$old_jobs"; IPV6_PROBE_CONNECT_TIMEOUT="$old_connect"; IPV6_PROBE_TIMEOUT="$old_timeout"; IPV6_PROBE_TOTAL_TIMEOUT="$old_total"; return 0; }
 [[ -z "$value" ]] || IPV6_PROBE_TIMEOUT="$value"
 read -r -p "整批检测等待上限秒数 [$IPV6_PROBE_TOTAL_TIMEOUT]: " value || { PORT_BASE="$old_port"; PROTOCOLS="$old_protocols"; MAX_INSTANCES="$old_max"; IPV6_PROBE_JOBS="$old_jobs"; IPV6_PROBE_CONNECT_TIMEOUT="$old_connect"; IPV6_PROBE_TIMEOUT="$old_timeout"; IPV6_PROBE_TOTAL_TIMEOUT="$old_total"; return 0; }
 [[ -z "$value" ]] || IPV6_PROBE_TOTAL_TIMEOUT="$value"
 if ! ( valid_port "$PORT_BASE" && [[ "$MAX_INSTANCES" =~ ^[1-9][0-9]*$ ]] && validate_protocols && validate_probe_settings && (( 10#$PORT_BASE + 10#$MAX_INSTANCES * ${#VALID_PROTOCOLS[@]} - 1 <= 65535 )) ); then
   PORT_BASE="$old_port"; PROTOCOLS="$old_protocols"; MAX_INSTANCES="$old_max"
   IPV6_PROBE_JOBS="$old_jobs"; IPV6_PROBE_CONNECT_TIMEOUT="$old_connect"
   IPV6_PROBE_TIMEOUT="$old_timeout"; IPV6_PROBE_TOTAL_TIMEOUT="$old_total"
   log "参数无效，已恢复原值；设置未保存"
   return 1
 fi
 save_manager_settings || {
   PORT_BASE="$old_port"; PROTOCOLS="$old_protocols"; MAX_INSTANCES="$old_max"
   IPV6_PROBE_JOBS="$old_jobs"; IPV6_PROBE_CONNECT_TIMEOUT="$old_connect"
   IPV6_PROBE_TIMEOUT="$old_timeout"; IPV6_PROBE_TOTAL_TIMEOUT="$old_total"
   log "设置保存失败，已恢复原值"
   return 1
 }
 log "参数已保存；下次安装/初始化时生效"
}
show_logs(){
  need_root
  command -v journalctl >/dev/null 2>&1 || die "缺少 journalctl"
  printf '\n最近 80 行服务日志：\n'
  journalctl -u xrayH-ipv6-batch.service -n 80 --no-pager || true
}
interactive_menu(){
  need_root
  while true; do
    printf '\n'
    printf '====================================================\n'
    printf '       XrayH IPv6 多出口一键安装 / 管理面板\n'
    printf '====================================================\n'
    printf '  版本：%s    默认 IPv6 检测并发：%s\n' "$VERSION" "$IPV6_PROBE_JOBS"
    printf '----------------------------------------------------\n'
    printf '  1. 一键安装 / 初始化\n'
    printf '  2. 扫描并检测 IPv6 出口\n'
    printf '  3. 查看部署实例和运行状态\n'
    printf '  4. 服务启停 / 重启管理\n'
    printf '  5. 查看服务日志\n'
    printf '  6. 查看客户端配置文件\n'
    printf '  7. 查看当前检测参数\n'
    printf '  8. 修改并保存部署参数\n'
    printf '  9. 凭据管理（全部 / 按协议 / 指定实例轮换）\n'
    printf ' 10. 命令行帮助\n'
    printf '  0. 退出\n'
    printf '====================================================\n'
    read -r -p '请输入菜单编号: ' choice || { printf '\n'; return 0; }
    case "$choice" in
      1) install_all ;;
      2)
        deps
        validate_protocols
        [[ -n "$PUBLIC_IPV4" ]] || PUBLIC_IPV4="$(discover_public_ipv4 || true)"
        is_global4 "$PUBLIC_IPV4" || { log "无法自动确定公网 IPv4"; continue; }
        valid_port "$PORT_BASE" || { log "PORT_BASE 无效"; continue; }
        scan
        ;;
      3) status ;;
      4) service_menu ;;
      5) show_logs ;;
      6) client_config_menu ;;
      7)
        printf '\nIPv6 并发检测数：%s\n连接超时：%s 秒\n单地址超时：%s 秒\n整批等待上限：%s 秒\n最大实例数：%s\n起始端口：%s\n协议：%s\n' \
          "$IPV6_PROBE_JOBS" "$IPV6_PROBE_CONNECT_TIMEOUT" "$IPV6_PROBE_TIMEOUT" \
          "$IPV6_PROBE_TOTAL_TIMEOUT" "$MAX_INSTANCES" "$PORT_BASE" "$PROTOCOLS"
        ;;
      8) settings_menu ;;
      9) credentials_menu ;;
      10) usage ;;
      0) return 0 ;;
      *) log "无效选项，请重新选择" ;;
    esac
  done
}

if [[ "${XRAYH_BATCH_LIBRARY_ONLY:-0}" != 1 ]]; then
case "${1:---menu}" in
 --help|-h) usage ;;
 --menu) [[ -t 0 ]] || die "--menu 需要交互式终端"; interactive_menu ;;
 --version|-v) echo "$VERSION" ;;
 --scan) need_root; deps; validate_protocols; [[ -n "$PUBLIC_IPV4" ]] || PUBLIC_IPV4="$(discover_public_ipv4 || true)"; is_global4 "$PUBLIC_IPV4" || die "无法自动确定公网 IPv4，请设置 PUBLIC_IPV4"; valid_port "$PORT_BASE" || die "PORT_BASE 无效"; scan ;;
 --install) install_all ;;
 --rotate-credentials) rotate_credentials "${2:-all}" ;;
 --status) status ;;
 *) usage; die "未知参数：$1" ;;
esac
fi
