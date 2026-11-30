#!/usr/bin/env bash
ensure_mihomo() {
  if [[ -e "$MIHOMO_BIN" ]]; then
    local existing_version=""
    if [[ -x "$MIHOMO_BIN" ]] && existing_version="$("$MIHOMO_BIN" -v 2>&1)"; then
      echo "✅ 检测到主控 Mihomo 已安装：${existing_version%%$'\n'*}"
      echo "   按要求跳过内核下载与替换。"
      return 0
    fi
    echo "❌ 检测到 $MIHOMO_BIN 已存在，但无法成功执行版本检查。" >&2
    echo "   为避免覆盖现有内核，安装器不会自动替换；请先检查文件和权限。" >&2
    return 1
  fi

  local arch="" candidate="" candidate_version="" installed_version="" tmpdir="" release_json_file=""
  # 识别 CPU 架构
  case "$(uname -m)" in
    x86_64|amd64) arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *)
      echo "❌ 当前架构 $(uname -m) 暂不支持自动安装 Mihomo（仅支持 amd64/arm64）。" >&2
      return 1
      ;;
  esac

  echo "ℹ️ 未检测到主控 Mihomo，正在查询 GitHub 最新稳定版..."
  release_json_file="$INSTALL_TMP_DIR/mihomo-release.json"
  if ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    https://api.github.com/repos/MetaCubeX/mihomo/releases/latest \
    -o "$release_json_file"; then
    echo "❌ 无法读取 Mihomo 最新稳定版发布信息。" >&2
    return 1
  fi

  tmpdir="$(mktemp -d "$INSTALL_TMP_DIR/mihomo.XXXXXX")"
  candidate="$tmpdir/mihomo"
  if ! python3 "$ROOT/scripts/lib/mihomo-release.py" \
    --arch "$arch" \
    --metadata "$release_json_file" \
    --output "$candidate"; then
    echo "❌ Mihomo Release 解析、下载或完整性校验失败；拒绝安装。" >&2
    rm -rf "$tmpdir"
    return 1
  fi
  chmod 0755 "$candidate"
  # 试运行确认可执行
  if ! candidate_version="$("$candidate" -v 2>&1)"; then
    echo "❌ 下载的 Mihomo 二进制无法运行，拒绝安装。" >&2
    printf '%s\n' "$candidate_version" >&2
    rm -rf "$tmpdir"
    return 1
  fi

  install -d -o root -g root -m 0755 "$MIHOMO_DIR"
  install -o root -g root -m 0755 "$candidate" "$MIHOMO_BIN"
  if ! installed_version="$("$MIHOMO_BIN" -v 2>&1)"; then
    echo "❌ Mihomo 安装后版本检查失败。" >&2
    rm -f "$MIHOMO_BIN"
    rm -rf "$tmpdir"
    return 1
  fi
  rm -rf "$tmpdir"
  echo "✅ 已安装主控 Mihomo：${installed_version%%$'\n'*}"
}
