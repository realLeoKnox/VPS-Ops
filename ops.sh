#!/usr/bin/env bash
# ==============================================================================
# VPS Ops Toolkit (ops.sh)
# 常用 Linux 运维一体化交互脚本（支持交互菜单与子命令直达）
# ==============================================================================

set -u

OPS_VERSION="1.5.0"
OPS_REPO_RAW_URL="https://raw.githubusercontent.com/realLeoKnox/VPS-Ops/main/ops.sh"
OPS_SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"

# ------------------------------------------------------------------------------
# 终端颜色与输出函数
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'
  C_CYAN=$'\033[36m'
else
  C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
fi

msg()  { printf '%s[*]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()  { printf '%s[x]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
step() { printf '%s==> %s%s\n' "$C_CYAN" "$*" "$C_RESET"; }
die()  { err "$*"; exit 1; }

# ------------------------------------------------------------------------------
# TTY 输入封装（兼容 curl ... | bash 与测试模式）
# ------------------------------------------------------------------------------
TTY_FD=0
init_tty() {
  if [[ "${OPS_USE_STDIN:-0}" != "1" ]] && [[ -r /dev/tty ]]; then
    exec 3</dev/tty
    TTY_FD=3
  else
    TTY_FD=0
  fi
}

read_prompt() {
  local __var="$1" __prompt="$2" __default="${3-}" __ops_val=""
  if [[ -n "$__default" ]]; then
    IFS= read -r -u "$TTY_FD" -p "${__prompt} [${__default}]: " __ops_val || return 1
    printf -v "$__var" '%s' "${__ops_val:-$__default}"
  else
    IFS= read -r -u "$TTY_FD" -p "${__prompt}: " __ops_val || return 1
    printf -v "$__var" '%s' "$__ops_val"
  fi
}

read_secret() {
  local __var="$1" __prompt="$2" __ops_val=""
  IFS= read -r -s -u "$TTY_FD" -p "${__prompt}: " __ops_val || return 1
  printf '\n'
  printf -v "$__var" '%s' "$__ops_val"
}

confirm_yn() {
  local prompt="$1" default="${2:-N}" hint="[y/N]" ans=""
  if [[ "$default" =~ ^[Yy]$ ]]; then
    hint="[Y/n]"
  fi
  IFS= read -r -u "$TTY_FD" -p "${prompt} ${hint}: " ans || return 1
  ans="${ans:-$default}"
  [[ "$ans" =~ ^[Yy]$ ]]
}

pause_enter() {
  local _dummy=""
  printf '\n'
  IFS= read -r -u "$TTY_FD" -p "按回车键返回主菜单..." _dummy || true
}

# ------------------------------------------------------------------------------
# 通用辅助函数
# ------------------------------------------------------------------------------
require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "该功能需要 root 权限，请使用 root 或 sudo 运行。"
    return 1
  fi
}

require_cmds() {
  local missing=() c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  if ((${#missing[@]} > 0)); then
    err "缺少必要命令: ${missing[*]}"
    return 1
  fi
}

is_valid_hostname() {
  local name="$1"
  printf '%s' "$name" | grep -qE '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
}

is_valid_ipv4() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS='.' o1 o2 o3 o4
  read -r o1 o2 o3 o4 <<< "$ip"
  (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

is_valid_ipv6() {
  local ip="$1"
  [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]]
}

shell_quote_single() {
  local s="$1"
  printf "'%s'" "${s//\'/\'\\\'\'}"
}

mask_proxy_url() {
  local url="$1"
  printf '%s' "$url" | sed -E 's#^([a-zA-Z0-9+.-]+://)([^/@:]+):([^/@]*)@#\1\2:******@#'
}

urlencode() {
  local LC_ALL=C
  local string="$1"
  local length="${#string}"
  local encoded="" pos char hex
  for ((pos = 0; pos < length; pos++)); do
    char="${string:$pos:1}"
    case "$char" in
      [a-zA-Z0-9.~_-])
        encoded+="$char"
        ;;
      *)
        printf -v hex '%%%02X' "'$char"
        encoded+="$hex"
        ;;
    esac
  done
  printf '%s' "$encoded"
}

# 解析 Swap 大小（支持 512M / 1G / 2048，纯数字默认按 MB），输出 MB 整数
parse_size_to_mb() {
  local raw="$1"
  raw="$(printf '%s' "$raw" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  if [[ "$raw" =~ ^([0-9]+)(M|MB)?$ ]]; then
    local val=$((10#${BASH_REMATCH[1]}))
    (( val > 0 )) || return 1
    printf '%d' "$val"
    return 0
  elif [[ "$raw" =~ ^([0-9]+)(G|GB)$ ]]; then
    local val=$((10#${BASH_REMATCH[1]} * 1024))
    (( val > 0 )) || return 1
    printf '%d' "$val"
    return 0
  fi
  return 1
}

detect_os_name() {
  if [[ -r /etc/os-release ]]; then
    awk -F= '/^PRETTY_NAME=/{gsub(/^"|"$/,"",$2); print $2; exit}' /etc/os-release
  else
    uname -s
  fi
}

is_alpine() {
  [[ -f /etc/alpine-release ]]
}

detect_virt_type() {
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    systemd-detect-virt 2>/dev/null || echo "unknown"
    return 0
  fi
  if [[ -f /.dockerenv ]]; then
    echo "docker"
  elif [[ -f /run/.containerenv ]]; then
    echo "podman"
  elif [[ -r /proc/1/environ ]] && tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -qi '^container=lxc'; then
    echo "lxc"
  elif [[ -f /proc/user_beancounters ]]; then
    echo "openvz"
  else
    echo "unknown"
  fi
}

# 兼容 GNU/BSD/BusyBox df：自动合并超长设备名导致的折行输出
parse_df_output() {
  awk '
    NR == 1 { next }
    NF == 1 { dev = $1; next }
    {
      if (dev != "") {
        $0 = dev " " $0
        dev = ""
      }
      print
      exit
    }
  '
}

df_root_line() {
  df "$@" / 2>/dev/null | parse_df_output
}

get_root_fstype() {
  local fs=""
  if [[ -r /proc/mounts ]]; then
    fs="$(awk '$2 == "/" { t = $3 } END { print t }' /proc/mounts 2>/dev/null || true)"
  fi
  if [[ -z "$fs" ]]; then
    fs="$(df_root_line -T | awk '{print $2}')"
  fi
  printf '%s' "${fs:-unknown}"
}

# 兼容 GNU free 与 Alpine BusyBox（优先 /proc/meminfo，避免 BusyBox free 不支持 -h / 缺 available 列）
format_meminfo_table() {
  local meminfo_file="${1:-/proc/meminfo}"
  awk '
    function h(kb) {
      if (kb >= 1048576) return sprintf("%.1fGi", kb / 1048576)
      if (kb >= 1024)    return sprintf("%.0fMi", kb / 1024)
      return sprintf("%dKi", kb)
    }
    /^MemTotal:/     { mt = $2 }
    /^MemFree:/      { mf = $2 }
    /^MemAvailable:/ { ma = $2; has_ma = 1 }
    /^Buffers:/      { mb = $2 }
    /^Cached:/       { mc = $2 }
    /^SwapTotal:/    { st = $2 }
    /^SwapFree:/     { sf = $2 }
    END {
      if (!has_ma) ma = mf + mb + mc
      mu = mt - ma; if (mu < 0) mu = 0
      su = st - sf; if (su < 0) su = 0
      printf "              total        used        avail\n"
      printf "Mem:      %9s   %9s   %9s\n", h(mt), h(mu), h(ma)
      printf "Swap:     %9s   %9s   %9s\n", h(st), h(su), h(sf)
    }
  ' "$meminfo_file"
}

show_mem_human() {
  if command -v free >/dev/null 2>&1 && free -h >/dev/null 2>&1; then
    free -h
  elif [[ -r /proc/meminfo ]]; then
    format_meminfo_table /proc/meminfo
  else
    echo "（当前系统无法获取内存信息）"
  fi
}

get_swap_compact() {
  if command -v free >/dev/null 2>&1 && free -h >/dev/null 2>&1; then
    free -h | awk '/^Swap:/{print $3 "/" $2}'
  elif [[ -r /proc/meminfo ]]; then
    awk '
      function h(kb) {
        if (kb >= 1048576) return sprintf("%.1fG", kb / 1048576)
        if (kb >= 1024)    return sprintf("%.0fM", kb / 1024)
        return sprintf("%dK", kb)
      }
      /^SwapTotal:/ { st = $2 }
      /^SwapFree:/  { sf = $2 }
      END {
        su = st - sf; if (su < 0) su = 0
        printf "%s/%s", h(su), h(st)
      }
    ' /proc/meminfo
  else
    printf '%s' "-"
  fi
}

is_swapfile_active() {
  local target="$1"
  if [[ -r /proc/swaps ]]; then
    awk 'NR > 1 { print $1 }' /proc/swaps | grep -qx "$target"
  elif command -v swapon >/dev/null 2>&1; then
    swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$target"
  else
    return 1
  fi
}

show_swap_devices() {
  if command -v swapon >/dev/null 2>&1 && swapon --show >/dev/null 2>&1; then
    local out
    out="$(swapon --show 2>/dev/null || true)"
    [[ -n "$out" ]] && printf '%s\n' "$out" || echo "（无）"
  elif [[ -r /proc/swaps ]]; then
    if (( $(wc -l < /proc/swaps) > 1 )); then
      cat /proc/swaps
    else
      echo "（无）"
    fi
  else
    echo "（无）"
  fi
}

# 安全合并 Docker daemon.json 的日志轮转配置（保留已有字段）
configure_docker_log_rotation() {
  local max_size="${1:-50m}" max_file="${2:-3}"
  local daemon_json="/etc/docker/daemon.json"

  if ! command -v python3 >/dev/null 2>&1; then
    warn "未检测到 python3，跳过自动合并 ${daemon_json}（请手动配置 log-opts）。"
    return 1
  fi

  mkdir -p /etc/docker
  if [[ -f "$daemon_json" ]]; then
    cp -a "$daemon_json" "${daemon_json}.bak.$(date +%Y%m%d-%H%M%S)"
  fi

  DOCKER_LOG_MAX_SIZE="$max_size" DOCKER_LOG_MAX_FILE="$max_file" \
  python3 - "$daemon_json" <<'PY' || return 1
import json, os, sys
path = sys.argv[1]
data = {}
if os.path.exists(path) and os.path.getsize(path) > 0:
    with open(path, 'r', encoding='utf-8') as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise SystemExit('daemon.json 顶层不是 JSON 对象')
data.setdefault('log-driver', 'json-file')
opts = data.get('log-opts')
if not isinstance(opts, dict):
    opts = {}
opts['max-size'] = os.environ['DOCKER_LOG_MAX_SIZE']
opts['max-file'] = os.environ['DOCKER_LOG_MAX_FILE']
data['log-opts'] = opts
tmp = path + '.tmp'
with open(tmp, 'w', encoding='utf-8') as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write('\n')
os.replace(tmp, path)
PY

  ok "已写入 Docker 日志轮转配置：${daemon_json} (max-size=${max_size}, max-file=${max_file})"
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker 2>/dev/null; then
    if confirm_yn "是否立即重启 docker 服务使新日志配置生效（会影响运行中容器）？" N; then
      systemctl restart docker || warn "重启 docker 失败，请手动检查"
    else
      msg "已保存配置，下次重启 docker 后对新建容器生效。"
    fi
  elif command -v rc-service >/dev/null 2>&1 && rc-service docker status >/dev/null 2>&1; then
    if confirm_yn "是否立即重启 docker 服务使新日志配置生效（会影响运行中容器）？" N; then
      rc-service docker restart || warn "重启 docker 失败，请手动检查"
    else
      msg "已保存配置，下次重启 docker 后对新建容器生效。"
    fi
  fi
}

# 同步 /etc/hosts（支持 127.0.1.1 及 127.0.0.1 行中残留的旧主机名）
sync_hosts_file() {
  local hosts_file="$1" old_host="$2" new_host="$3"
  local tmp_file
  tmp_file="$(mktemp)"

  if [[ -f "$hosts_file" ]]; then
    awk -v old="$old_host" -v nw="$new_host" '
      BEGIN { updated_127011 = 0 }
      /^[[:space:]]*127\.0\.1\.1([[:space:]]|$)/ {
        print "127.0.1.1 " nw
        updated_127011 = 1
        next
      }
      /^[[:space:]]*127\.0\.0\.1([[:space:]]|$)/ && old != "" && old != "localhost" {
        out = $1
        for (i = 2; i <= NF; i++) {
          tok = ($i == old ? nw : $i)
          out = out " " tok
        }
        print out
        next
      }
      { print }
      END {
        if (!updated_127011) {
          print "127.0.1.1 " nw
        }
      }
    ' "$hosts_file" > "$tmp_file"
  else
    printf '127.0.0.1 localhost\n127.0.1.1 %s\n' "$new_host" > "$tmp_file"
  fi

  cat "$tmp_file" > "$hosts_file"
  rm -f "$tmp_file"
}

# ==============================================================================
# 模块 1：修改主机名
# ==============================================================================
mod_hostname() {
  set -e
  require_root || return 1
  local old new
  old="$(hostname)"
  printf '\n%s=== 修改主机名 ===%s\n' "$C_BOLD" "$C_RESET"
  echo "当前主机名: $old"
  read_prompt new "请输入新主机名（小写字母/数字/连字符，如 hk-hytron-01）" || return 1

  if ! is_valid_hostname "$new"; then
    err "主机名不合法（需 1-63 位小写字母/数字/连字符，不能以连字符开头或结尾），已中止。"
    return 1
  fi

  if [[ "$old" == "$new" ]]; then
    ok "新主机名与当前一致（${old}），无需修改。"
    return 0
  fi

  if ! confirm_yn "确认将 ${old} 改为 ${new}？" N; then
    msg "已取消"
    return 0
  fi

  if command -v hostnamectl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    hostnamectl set-hostname "$new"
  else
    hostname "$new"
    printf '%s\n' "$new" > /etc/hostname
    if command -v rc-service >/dev/null 2>&1 && [[ -x /etc/init.d/hostname ]]; then
      rc-service hostname restart >/dev/null 2>&1 || true
    fi
  fi

  sync_hosts_file /etc/hosts "$old" "$new"

  # 云镜像防止重启后被 cloud-init 改回
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    printf 'preserve_hostname: true\n' > /etc/cloud/cloud.cfg.d/99-preserve-hostname.cfg
  fi

  ok "主机名: ${old} -> $(hostname)（执行 exec bash 可刷新当前提示符）"
}

# ==============================================================================
# 模块 2：瘦身拳（系统清理）
# ==============================================================================
mod_slim() {
  require_root || return 1
  printf '\n%s=== 系统瘦身拳 ===%s\n' "$C_BOLD" "$C_RESET"

  local has_journald=0 has_docker=0
  if command -v journalctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    has_journald=1
  fi
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    has_docker=1
  fi

  local log_max="100M" tmp_days="7" docker_log_max="50M"
  if (( has_journald == 1 )); then
    read_prompt log_max "journald 最大日志体积" "100M" || return 1
  fi
  read_prompt tmp_days "清理多少天未修改且未访问的临时文件" "7" || return 1
  if (( has_docker == 1 )); then
    read_prompt docker_log_max "截断超过该体积的 Docker 容器日志" "50M" || return 1
  fi

  if [[ ! "$tmp_days" =~ ^[0-9]+$ ]]; then
    err "天数必须是非负整数"
    return 1
  fi

  used_kb() {
    local kb
    kb="$(df_root_line -k | awk '{print $3}')"
    [[ "$kb" =~ ^[0-9]+$ ]] && printf '%s' "$kb" || printf '0'
  }

  local before_kb io_prefix=()
  before_kb="$(used_kb)"
  command -v nice >/dev/null 2>&1 && io_prefix+=(nice -n 19)
  command -v ionice >/dev/null 2>&1 && io_prefix+=(ionice -c3)

  if (( has_journald == 1 )); then
    step "journald 限制为 ${log_max}"
    mkdir -p /etc/systemd/journald.conf.d
    printf '[Journal]\nSystemMaxUse=%s\n' "$log_max" > /etc/systemd/journald.conf.d/99-size.conf
    systemctl restart systemd-journald || warn "重启 systemd-journald 失败"
    journalctl --rotate >/dev/null 2>&1 || true
    journalctl --vacuum-size="$log_max" >/dev/null 2>&1 || true
  fi

  if command -v apt-get >/dev/null 2>&1; then
    step "apt：自动卸载、清除残留配置、清缓存"
    export DEBIAN_FRONTEND=noninteractive
    local apt_opts=(-o DPkg::Lock::Timeout=120 -qq)
    apt-get "${apt_opts[@]}" autoremove --purge -y >/dev/null || true
    local rc_pkgs
    rc_pkgs="$(dpkg -l 2>/dev/null | awk '/^rc/{print $2}')"
    if [[ -n "$rc_pkgs" ]]; then
      # shellcheck disable=SC2086
      apt-get "${apt_opts[@]}" purge -y $rc_pkgs >/dev/null || true
    fi
    apt-get "${apt_opts[@]}" clean || true
  elif command -v dnf >/dev/null 2>&1; then
    step "dnf：自动卸载并清理缓存"
    dnf -q autoremove -y >/dev/null 2>&1 || true
    dnf -q clean all >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    step "yum：清理缓存"
    yum -q clean all >/dev/null 2>&1 || true
  elif command -v apk >/dev/null 2>&1; then
    step "apk：清缓存"
    apk cache clean >/dev/null 2>&1 || true
    rm -rf /var/cache/apk/*
  fi

  step "删除轮转后的旧日志"
  if [[ -d /var/log ]]; then
    "${io_prefix[@]}" find /var/log -xdev -type f \( -name '*.gz' -o -name '*.xz' -o -name '*.[0-9]' -o -name '*.old' \) -exec rm -f {} + 2>/dev/null || true
  fi

  # 使用 -mtime 与 -atime 双条件，并用 -exec rm -f 兼容所有 BusyBox find 版本
  step "清理 ${tmp_days} 天未修改且未访问的临时文件"
  local tmp_dirs=()
  [[ -d /tmp ]] && tmp_dirs+=(/tmp)
  [[ -d /var/tmp ]] && tmp_dirs+=(/var/tmp)
  if (( ${#tmp_dirs[@]} > 0 )); then
    "${io_prefix[@]}" find "${tmp_dirs[@]}" -xdev -mindepth 1 -type f -mtime "+${tmp_days}" -atime "+${tmp_days}" -exec rm -f {} + 2>/dev/null || true
  fi

  if (( has_docker == 1 )); then
    step "Docker：悬空镜像、构建缓存、超过 ${docker_log_max} 的容器日志"
    docker image prune -f >/dev/null || true
    docker builder prune -f >/dev/null 2>&1 || true
    if [[ -d /var/lib/docker/containers ]]; then
      local docker_mb docker_kb
      if docker_mb="$(parse_size_to_mb "$docker_log_max")"; then
        docker_kb=$((docker_mb * 1024))
        # BusyBox find 兼容 +<N>k 语法，且使用 : > "$f" 避免最小系统缺少 truncate
        find /var/lib/docker/containers -name '*-json.log' -size "+${docker_kb}k" -exec sh -c 'for f in "$@"; do : > "$f"; done' _ {} + 2>/dev/null || true
      fi
    fi

    if [[ ! -f /etc/docker/daemon.json ]] || ! grep -q '"max-size"' /etc/docker/daemon.json 2>/dev/null; then
      printf '\n'
      warn "检测到 /etc/docker/daemon.json 尚未配置日志轮转限额（仅手动截断治标不治本）。"
      if confirm_yn "是否顺便配置 Docker 全局日志轮转（max-size=50m, max-file=3）？" N; then
        configure_docker_log_rotation "50m" "3" || true
      fi
    fi
  fi

  local after_kb freed_mb
  after_kb="$(used_kb)"
  freed_mb=$(( (before_kb - after_kb) / 1024 ))
  printf '\n'
  df_root_line -h | awk -v f="$freed_mb" '{printf "根分区：已用 %s / %s（%s），本次释放 %s MB\n",$3,$2,$5,f}'
}

# ==============================================================================
# 模块 3：开启 TCP BBR
# ==============================================================================
mod_bbr() {
  set -e
  require_root || return 1
  printf '\n%s=== 开启 TCP BBR ===%s\n' "$C_BOLD" "$C_RESET"

  local virt
  virt="$(detect_virt_type)"
  case "$virt" in
    lxc*|openvz|docker|podman)
      err "检测到容器环境 (${virt})，无法直接修改内核开启 BBR。"
      return 1
      ;;
  esac

  require_cmds sysctl || return 1

  local cur_cc cur_qdisc
  cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  cur_qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"

  if [[ "$cur_cc" == "bbr" && "$cur_qdisc" == "fq" ]]; then
    ok "BBR 已开启（cc=bbr, qdisc=fq），无需改动。"
    return 0
  fi

  modprobe tcp_bbr 2>/dev/null || true
  if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    err "当前内核不支持 BBR：$(uname -r)"
    return 1
  fi

  mkdir -p /etc/modules-load.d /etc/sysctl.d
  printf 'tcp_bbr\n' > /etc/modules-load.d/bbr.conf
  # Alpine/OpenRC 兼容：若存在 /etc/modules 也追加 tcp_bbr
  if [[ -f /etc/modules ]] && ! grep -qx 'tcp_bbr' /etc/modules 2>/dev/null; then
    printf 'tcp_bbr\n' >> /etc/modules
  fi
  printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' > /etc/sysctl.d/99-bbr.conf

  # BusyBox sysctl 不支持 --system，自动回退 sysctl -p
  if ! sysctl --system >/dev/null 2>&1; then
    sysctl -p /etc/sysctl.d/99-bbr.conf >/dev/null
  fi

  ok "cc=$(sysctl -n net.ipv4.tcp_congestion_control)  qdisc=$(sysctl -n net.core.default_qdisc)"
}

# ==============================================================================
# 模块 4：Swap 交互式管理（新增 / 修改大小 / 删除 / swappiness / 兼容 Btrfs）
# ==============================================================================
mod_swap() {
  require_root || return 1
  printf '\n%s=== Swap 交互式管理 ===%s\n' "$C_BOLD" "$C_RESET"

  local swapfile="/swapfile"
  local root_fstype
  root_fstype="$(get_root_fstype)"

  show_swap_state() {
    echo "当前内存与 Swap："
    show_mem_human
    echo
    echo "当前已启用 Swap 设备："
    show_swap_devices
    echo
    local root_disk_desc
    root_disk_desc="$(df_root_line -h | awk '{print $4 " / " $2 " (已用 " $5 ")"}')"
    echo "根分区：文件系统 ${root_fstype:-unknown}，可用 ${root_disk_desc:-未知}"
    if [[ -r /proc/sys/vm/swappiness ]]; then
      echo "当前 vm.swappiness：$(cat /proc/sys/vm/swappiness)"
    fi
  }

  show_swap_state
  printf '\n'
  echo "1) 创建或修改 ${swapfile} 大小"
  echo "2) 调整 vm.swappiness"
  echo "3) 关闭并删除 ${swapfile}"
  echo "0) 返回"
  local op
  read_prompt op "请选择操作" "1" || return 1

  case "$op" in
    1)
      local size_in size_mb avail_kb avail_mb
      read_prompt size_in "请输入目标 Swap 大小（如 512M / 1G / 2G，纯数字默认 MB）" "1G" || return 1
      if ! size_mb="$(parse_size_to_mb "$size_in")"; then
        err "无效大小格式：${size_in}"
        return 1
      fi

      local cur_file_mb=0
      if [[ -f "$swapfile" ]]; then
        cur_file_mb=$(( $(stat -c '%s' "$swapfile" 2>/dev/null || echo 0) / 1024 / 1024 ))
      fi
      avail_kb="$(df_root_line -k | awk '{print $4}')"
      avail_mb=$(( ${avail_kb:-0} / 1024 ))
      local effective_avail=$(( avail_mb + cur_file_mb ))
      if (( size_mb >= effective_avail - 128 )); then
        err "目标大小 ${size_mb}MB 超出根分区安全可用空间（约 ${effective_avail}MB，已预留 128MB 缓冲）。"
        return 1
      fi

      if is_swapfile_active "$swapfile"; then
        warn "检测到已启用 ${swapfile}（约 ${cur_file_mb}MB），修改大小需要先 swapoff。"
        local swap_used_mb=0 mem_avail_mb=0
        if [[ -r /proc/meminfo ]]; then
          swap_used_mb="$(awk '/^SwapTotal:/{t=$2} /^SwapFree:/{f=$2} END{u=t-f; print (u>0 ? int(u/1024) : 0)}' /proc/meminfo)"
          mem_avail_mb="$(awk '/^MemAvailable:/{a=$2;h=1} /^MemFree:/{f=$2} /^Buffers:/{b=$2} /^Cached:/{c=$2} END{print int((h?a:f+b+c)/1024)}' /proc/meminfo)"
        fi
        if (( swap_used_mb > mem_avail_mb )); then
          warn "当前已用 Swap (${swap_used_mb}MB) 大于可用内存 (${mem_avail_mb}MB)，swapoff 可能触发 OOM！"
        fi
        confirm_yn "确认先关闭并重建 ${swapfile} 为 ${size_mb}MB？" N || { msg "已取消"; return 0; }
        swapoff "$swapfile" || { err "swapoff 失败"; return 1; }
        rm -f "$swapfile"
      elif [[ -e "$swapfile" ]]; then
        confirm_yn "检测到未启用的 ${swapfile}，是否覆盖重建为 ${size_mb}MB？" N || { msg "已取消"; return 0; }
        rm -f "$swapfile"
      else
        confirm_yn "确认创建 ${size_mb}MB 的 ${swapfile}？" Y || { msg "已取消"; return 0; }
      fi

      # 捕获中断，避免残留半截文件
      trap 'rm -f -- "$swapfile"; err "操作中断，已清理未完成的 ${swapfile}"; exit 130' INT TERM

      # Btrfs 必须先创建空文件并关闭 COW（chattr +C），否则 swapon 会失败
      if [[ "$root_fstype" == "btrfs" ]]; then
        step "检测到 Btrfs 文件系统，为 ${swapfile} 设置 nocow (chattr +C)..."
        : > "$swapfile"
        chmod 600 "$swapfile"
        if command -v chattr >/dev/null 2>&1; then
          chattr +C "$swapfile" || warn "chattr +C 失败，swapon 可能不兼容当前 Btrfs 配置"
        else
          warn "未找到 chattr 命令，Btrfs 上 swapon 可能会失败"
        fi
      fi

      step "写入 ${size_mb}MB Swap 文件（${swapfile}）..."
      local dd_args=(if=/dev/zero of="$swapfile" bs=1M count="$size_mb" conv=notrunc)
      if dd --help 2>&1 | grep -q 'status='; then
        dd_args+=(status=progress)
      fi
      if ! dd "${dd_args[@]}"; then
        rm -f "$swapfile"
        trap - INT TERM
        err "写入 ${swapfile} 失败，已清理残留文件。"
        return 1
      fi
      chmod 600 "$swapfile"
      mkswap "$swapfile" >/dev/null
      if ! swapon "$swapfile"; then
        rm -f "$swapfile"
        trap - INT TERM
        err "swapon 失败（如在 LXC/OpenVZ 容器中或不支持的文件系统上可能无法开启），已清理。"
        return 1
      fi
      trap - INT TERM

      if ! grep -qE "^${swapfile}[[:space:]]" /etc/fstab 2>/dev/null; then
        printf '%s none swap sw 0 0\n' "$swapfile" >> /etc/fstab
      fi

      ok "Swap 配置完成！"
      show_swap_devices
      show_mem_human
      ;;

    2)
      local swappiness
      read_prompt swappiness "请输入 vm.swappiness (0-100，VPS 常用 10~60)" "10" || return 1
      if [[ ! "$swappiness" =~ ^[0-9]+$ ]] || (( swappiness < 0 || swappiness > 100 )); then
        err "无效值，必须是 0-100 的整数。"
        return 1
      fi
      sysctl -w "vm.swappiness=${swappiness}" >/dev/null
      mkdir -p /etc/sysctl.d
      printf 'vm.swappiness = %s\n' "$swappiness" > /etc/sysctl.d/99-swap.conf
      ok "已设置 vm.swappiness = ${swappiness}（已持久化到 /etc/sysctl.d/99-swap.conf）"
      ;;

    3)
      if [[ ! -e "$swapfile" ]] && ! is_swapfile_active "$swapfile"; then
        warn "未检测到 ${swapfile}"
        return 0
      fi
      confirm_yn "确认关闭并彻底删除 ${swapfile}？" N || { msg "已取消"; return 0; }
      if is_swapfile_active "$swapfile"; then
        swapoff "$swapfile" || { err "swapoff 失败"; return 1; }
      fi
      rm -f "$swapfile"
      if [[ -f /etc/fstab ]]; then
        local tmp_fstab
        tmp_fstab="$(mktemp)"
        awk -v sf="$swapfile" '$1 != sf' /etc/fstab > "$tmp_fstab"
        cat "$tmp_fstab" > /etc/fstab
        rm -f "$tmp_fstab"
      fi
      ok "已删除 ${swapfile} 并移除 /etc/fstab 对应条目。"
      show_mem_human
      ;;

    0)
      msg "返回主菜单"
      ;;

    *)
      err "无效选择"
      return 1
      ;;
  esac
}

# ==============================================================================
# 模块 5：Ookla SpeedTest（支持临时测速用完即删 / 永久安装 / 卸载）
# ==============================================================================
mod_speedtest() {
  set -e
  printf '\n%s=== Ookla SpeedTest ===%s\n' "$C_BOLD" "$C_RESET"
  require_cmds curl tar || return 1

  local bin_path="" cleanup_dir="" mode=""
  trap '[[ -z "${cleanup_dir:-}" ]] || rm -rf -- "$cleanup_dir"' EXIT

  download_ookla_to_dir() {
    local dst_dir="$1" arch_tag tgz_name url
    case "$(uname -m)" in
      x86_64|amd64)  arch_tag="x86_64" ;;
      aarch64|arm64) arch_tag="aarch64" ;;
      armv7l)        arch_tag="armhf" ;;
      i386|i686)     arch_tag="i386" ;;
      *) err "暂不支持的 CPU 架构: $(uname -m)"; return 1 ;;
    esac
    tgz_name="ookla-speedtest-1.2.0-linux-${arch_tag}.tgz"
    url="https://install.speedtest.net/app/cli/${tgz_name}"
    step "下载 ${tgz_name}..."
    curl -fsSL --connect-timeout 15 --retry 2 "$url" -o "${dst_dir}/${tgz_name}"
    tar -xzf "${dst_dir}/${tgz_name}" -C "$dst_dir" speedtest
    chmod 755 "${dst_dir}/speedtest"
  }

  if command -v speedtest >/dev/null 2>&1 && speedtest --version 2>/dev/null | grep -qi 'ookla'; then
    local existing_bin
    existing_bin="$(command -v speedtest)"
    ok "已检测到 Ookla Speedtest: ${existing_bin}"
    echo "1) 直接测速"
    echo "2) 重新下载安装到 /usr/local/bin/speedtest 并测速"
    echo "3) 卸载 /usr/local/bin/speedtest"
    echo "0) 返回"
    read_prompt mode "请选择操作" "1" || return 1
    case "$mode" in
      1) bin_path="$existing_bin" ;;
      2)
        require_root || return 1
        cleanup_dir="$(mktemp -d)"
        download_ookla_to_dir "$cleanup_dir"
        install -m 755 "${cleanup_dir}/speedtest" /usr/local/bin/speedtest
        rm -rf "$cleanup_dir"; cleanup_dir=""
        bin_path="/usr/local/bin/speedtest"
        ok "已更新 /usr/local/bin/speedtest"
        ;;
      3)
        require_root || return 1
        if [[ -f /usr/local/bin/speedtest ]]; then
          rm -f /usr/local/bin/speedtest
          ok "已卸载 /usr/local/bin/speedtest"
        else
          warn "未找到 /usr/local/bin/speedtest（当前命令位于 ${existing_bin}，请通过包管理器卸载）"
        fi
        return 0
        ;;
      0) msg "返回主菜单"; return 0 ;;
      *) err "无效选择"; return 1 ;;
    esac
  else
    echo "1) 临时下载并测速，测完自动删除（推荐，不残留文件且无需 root）"
    echo "2) 安装到 /usr/local/bin/speedtest 并测速（保留命令）"
    echo "0) 返回"
    read_prompt mode "请选择方式" "1" || return 1
    case "$mode" in
      1)
        cleanup_dir="$(mktemp -d)"
        download_ookla_to_dir "$cleanup_dir"
        bin_path="${cleanup_dir}/speedtest"
        ;;
      2)
        require_root || return 1
        cleanup_dir="$(mktemp -d)"
        download_ookla_to_dir "$cleanup_dir"
        install -m 755 "${cleanup_dir}/speedtest" /usr/local/bin/speedtest
        rm -rf "$cleanup_dir"; cleanup_dir=""
        bin_path="/usr/local/bin/speedtest"
        ok "已安装到 /usr/local/bin/speedtest"
        ;;
      0) msg "返回主菜单"; return 0 ;;
      *) err "无效选择"; return 1 ;;
    esac
  fi

  local server_id=""
  read_prompt server_id "指定测速节点 Server ID（留空自动选择最佳节点）" "" || return 1
  if [[ -n "$server_id" ]] && [[ ! "$server_id" =~ ^[0-9]+$ ]]; then
    err "Server ID 必须是纯数字"
    return 1
  fi

  # Alpine (musl) 下官方 Ookla 二进制依赖 glibc，需要 gcompat + libstdc++ 兼容层
  if is_alpine && ! "$bin_path" --version >/dev/null 2>&1; then
    warn "检测到 Alpine Linux (musl)，官方 Ookla SpeedTest 二进制需要 gcompat 与 libstdc++ 兼容层。"
    if [[ "${EUID:-$(id -u)}" -eq 0 ]] && command -v apk >/dev/null 2>&1; then
      if confirm_yn "是否通过 apk 安装 gcompat 和 libstdc++ 后继续测速？" Y; then
        apk add --no-cache gcompat libstdc++ || { err "安装兼容层失败"; return 1; }
      else
        msg "已取消（也可手动安装 apk add py3-speedtest-cli 使用 Python 版测速）"
        return 1
      fi
    else
      err "请以 root 运行：apk add gcompat libstdc++，然后重试。"
      return 1
    fi
  fi

  if [[ -n "$server_id" ]]; then
    "$bin_path" --accept-license --accept-gdpr -s "$server_id"
  else
    "$bin_path" --accept-license --accept-gdpr
  fi

  if [[ -n "$cleanup_dir" ]]; then
    rm -rf -- "$cleanup_dir"
    cleanup_dir=""
    ok "测速完成，已自动清理临时 Speedtest 文件。"
  fi
}

# ==============================================================================
# 模块 6：快速 GOST 开 SOCKS5 / HTTP 代理（实例管理器）
# ==============================================================================
mod_gost() {
  set -Eeuo pipefail
  umask 077

  local VER="3.3.0"
  local PREFIX="/usr/local/bin"
  local CONF_DIR="/etc/gost/instances"
  local BACKUP_DIR="/var/backups/gost-manager"
  local UNIT_DIR="/etc/systemd/system"
  local GOST_USER="gost"
  local TMP=""
  trap '[[ -z "${TMP:-}" ]] || rm -rf -- "$TMP"' EXIT

  require_root || return 1
  if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
    err "GOST 实例管理器当前依赖 systemd（检测不到运行中的 systemd，如 Alpine OpenRC 环境暂不支持托管 systemd unit）。"
    return 1
  fi
  require_cmds systemctl python3 curl tar sha256sum awk grep ss install mktemp cp || return 1

  local ARCH="" BINARY="" SVC="" UNIT="" DROP="" CONF="" BK=""
  local PORT="" PROTO="" BIND="" IPV4="" AUTH="" USERNAME="" PASSWORD="" RUN_USER="root"

  gost_arch() {
    case "$(uname -m)" in
      x86_64|amd64)  ARCH="amd64" ;;
      aarch64|arm64) ARCH="arm64" ;;
      armv7l)        ARCH="armv7" ;;
      i386|i686)     ARCH="386" ;;
      *) die "暂不支持的 CPU 架构: $(uname -m)" ;;
    esac
  }

  gost_ensure_user() {
    if id -u "$GOST_USER" >/dev/null 2>&1; then
      RUN_USER="$GOST_USER"
      return 0
    fi
    if command -v useradd >/dev/null 2>&1; then
      if useradd --system --no-create-home --shell /usr/sbin/nologin "$GOST_USER" 2>/dev/null \
        || useradd -r -M -s /sbin/nologin "$GOST_USER" 2>/dev/null; then
        RUN_USER="$GOST_USER"
        return 0
      fi
    elif command -v adduser >/dev/null 2>&1; then
      if adduser -S -H -s /sbin/nologin "$GOST_USER" 2>/dev/null; then
        RUN_USER="$GOST_USER"
        return 0
      fi
    fi
    warn "无法创建低权限用户 ${GOST_USER}，将回退以 root 运行该实例。"
    RUN_USER="root"
  }

  gost_install_binary() {
    gost_arch
    BINARY="${PREFIX}/gost-v${VER}"
    if [[ -x "$BINARY" ]]; then
      "$BINARY" -V >/dev/null || die "已有二进制不可用: $BINARY"
      ok "复用 $BINARY"
      return
    fi
    TMP="$(mktemp -d)"
    local file="gost_${VER}_linux_${ARCH}.tar.gz"
    local url="https://github.com/go-gost/gost/releases/download/v${VER}"
    msg "下载 ${file}"
    curl -fLsS --retry 3 --connect-timeout 15 --max-time 120 "${url}/${file}" -o "${TMP}/${file}" || die "下载失败"
    curl -fLsS --retry 3 --connect-timeout 15 --max-time 30 "${url}/checksums.txt" -o "${TMP}/checksums.txt" || die "下载校验文件失败"
    local expected actual
    expected="$(awk -v f="$file" '$2==f || $2=="*"f {print $1}' "${TMP}/checksums.txt" | head -1)"
    [[ "$expected" =~ ^[[:xdigit:]]{64}$ ]] || die "缺少 SHA256 校验项"
    actual="$(sha256sum "${TMP}/${file}" | awk '{print $1}')"
    [[ "${expected,,}" == "${actual,,}" ]] || die "SHA256 不匹配"
    tar -xzf "${TMP}/${file}" -C "$TMP" || die "解压失败"
    [[ -f "${TMP}/gost" ]] || die "压缩包不含 gost"
    install -m 0755 "${TMP}/gost" "$BINARY"
    "$BINARY" -V || die "新版二进制无法执行"
    rm -rf "$TMP"; TMP=""
    ok "安装 ${BINARY} 完成"
  }

  gost_validate_name() {
    [[ "$SVC" =~ ^gost-[A-Za-z0-9_-]+$ ]] || die "服务名须为 gost- 开头的字母、数字、下划线、短横线"
  }

  gost_paths() {
    UNIT="${UNIT_DIR}/${SVC}.service"
    DROP="${UNIT_DIR}/${SVC}.service.d"
    CONF="${CONF_DIR}/${SVC}.json"
  }

  gost_service_info() {
    msg "服务：${SVC}"
    systemctl show "$SVC" -p ActiveState -p SubState -p User -p FragmentPath -p ExecStart --no-pager 2>/dev/null \
      | sed -E 's#(socks5?://|https?://)[^ @]+@#\1***@#g' || true
    systemctl cat "$SVC" 2>/dev/null \
      | sed -E 's#(socks5?://|https?://)[^ @]+@#\1***@#g' \
      | grep -E '^# |^User=|^ExecStart=|^RestrictAddressFamilies=|^Description=' || true
  }

  gost_port_in_use() {
    local bind_ip="$1" port="$2"
    if [[ "$bind_ip" == "0.0.0.0" || "$bind_ip" == "::" ]]; then
      ss -H -lnt | awk '{print $4}' | grep -Eq ":${port}$"
    else
      local target_addr="$bind_ip"
      [[ "$bind_ip" == *:* ]] && target_addr="[${bind_ip}]"
      ss -H -lnt | awk -v t="${target_addr}:${port}" -v p=":${port}" '
        $4 == t || $4 == "0.0.0.0" p || $4 == "*" p || $4 == "[::]" p { found = 1 }
        END { exit(found ? 0 : 1) }
      '
    fi
  }

  gost_config_wizard() {
    local choice
    read_prompt VER "GOST 版本号" "$VER" || die "终端输入中断"
    [[ "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9]+)*$ ]] || die "版本号格式非法"

    read_prompt PORT "监听端口" "50166" || die "终端输入中断"
    [[ "$PORT" =~ ^[0-9]{1,5}$ ]] || die "端口不合法"
    PORT=$((10#$PORT))
    (( PORT >= 1 && PORT <= 65535 )) || die "端口越界"

    read_prompt SVC "systemd 实例名" "gost-${PORT}" || die "终端输入中断"
    SVC="${SVC%.service}"
    gost_validate_name
    gost_paths

    printf '协议：1 SOCKS5；2 HTTP\n'
    read_prompt choice "选择" "1" || die "终端输入中断"
    case "$choice" in
      1) PROTO="socks5" ;;
      2) PROTO="http" ;;
      *) die "无效选项" ;;
    esac

    printf '监听：1 全部 IPv4；2 全部 IPv6；3 本机 IPv4；4 选择本机网卡 IP；5 手动输入 IP\n'
    read_prompt choice "选择" "1" || die "终端输入中断"
    case "$choice" in
      1) BIND="0.0.0.0" ;;
      2) BIND="::" ;;
      3) BIND="127.0.0.1" ;;
      4)
        require_cmds ip || die "缺少 ip 命令"
        local ADDRS=() i
        mapfile -t ADDRS < <(ip -o addr show | awk '$3=="inet" || $3=="inet6" {split($4,a,"/"); if(a[1]!="::1" && a[1]!="127.0.0.1" && a[1]!~/^fe80:/) print a[1]}')
        (( ${#ADDRS[@]} > 0 )) || die "没有检测到可用 IP"
        for i in "${!ADDRS[@]}"; do
          printf '%d) %s\n' "$((i + 1))" "${ADDRS[$i]}"
        done
        read_prompt choice "序号" "1" || die "终端输入中断"
        [[ "$choice" =~ ^[0-9]+$ ]] || die "无效序号"
        (( choice >= 1 && choice <= ${#ADDRS[@]} )) || die "序号越界"
        BIND="${ADDRS[$((choice - 1))]}"
        ;;
      5) read_prompt BIND "输入 IP" "0.0.0.0" || die "终端输入中断" ;;
      *) die "无效选项" ;;
    esac

    python3 - "$BIND" <<'PY' || die "IP 地址非法"
import ipaddress, sys
ipaddress.ip_address(sys.argv[1])
PY

    printf '出站模式：1 IPv4-only（严格限制进程 IPv6 socket）；2 双栈\n'
    read_prompt choice "选择" "1" || die "终端输入中断"
    case "$choice" in
      1) IPV4=1 ;;
      2) IPV4=0 ;;
      *) die "无效选项" ;;
    esac
    [[ "$IPV4" == 0 || "$BIND" != *:* ]] || die "严格 IPv4-only 与 IPv6 监听不能同时使用"

    read_prompt choice "启用用户名密码认证 Y/n" "Y" || die "终端输入中断"
    if [[ "$choice" =~ ^[Yy]$ ]]; then
      AUTH=1
      read_prompt USERNAME "用户名" "LeoKnox" || die "终端输入中断"
      [[ -n "$USERNAME" ]] || die "用户名为空"
      read_secret PASSWORD "代理密码（隐藏输入）" || die "密码输入中断"
      [[ -n "$PASSWORD" ]] || die "密码不可为空"
    elif [[ "$choice" =~ ^[Nn]$ ]]; then
      AUTH=0
      USERNAME=""
      PASSWORD=""
      warn "无认证公网代理风险极高"
      confirm_yn "确定继续无认证?" N || die "已取消"
    else
      die "无效认证选项"
    fi
  }

  gost_write_config() {
    gost_ensure_user
    install -d -m 0750 "$CONF_DIR"
    if [[ "$RUN_USER" != "root" ]]; then
      chown "root:${RUN_USER}" "$CONF_DIR" 2>/dev/null || true
    fi
    local output="$1"
    GOST_PROTO="$PROTO" GOST_BIND="$BIND" GOST_PORT="$PORT" GOST_NAME="$SVC" \
    GOST_AUTH="$AUTH" GOST_USERNAME="$USERNAME" GOST_PASSWORD="$PASSWORD" GOST_IPV4="$IPV4" \
    python3 - "$output" <<'PY'
import json, os, sys
x = os.environ
b = x['GOST_BIND']
addr = (f'[{b}]' if ':' in b else b) + ':' + x['GOST_PORT']
s = {
    'name': x['GOST_NAME'],
    'addr': addr,
    'handler': {'type': x['GOST_PROTO']},
    'listener': {'type': 'tcp'},
}
if x['GOST_AUTH'] == '1':
    s['handler']['auth'] = {'username': x['GOST_USERNAME'], 'password': x['GOST_PASSWORD']}
c = {'services': [s]}
if x['GOST_IPV4'] == '1':
    s['resolver'] = 'only-v4'
    c['resolvers'] = [{
        'name': 'only-v4',
        'nameservers': [
            {'addr': '1.1.1.1', 'only': 'ipv4'},
            {'addr': '8.8.8.8', 'only': 'ipv4'},
        ],
    }]
with open(sys.argv[1], 'w') as f:
    json.dump(c, f, ensure_ascii=False, indent=2)
PY
    if [[ "$RUN_USER" != "root" ]]; then
      chown "root:${RUN_USER}" "$output"
      chmod 0640 "$output"
    else
      chmod 0600 "$output"
    fi
  }

  gost_write_unit() {
    local output="$1"
    local cap_line=""
    if [[ "$RUN_USER" != "root" ]] && (( PORT < 1024 )); then
      cap_line="AmbientCapabilities=CAP_NET_BIND_SERVICE"
    fi
    cat > "$output" <<EOF
[Unit]
Description=GOST v${VER} ${PROTO} ${SVC}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${RUN_USER}
Group=${RUN_USER}
ExecStart=${BINARY} -C ${CONF}
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
${cap_line}
$( [[ "$IPV4" == 1 ]] && echo 'RestrictAddressFamilies=AF_UNIX AF_INET' || : )

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$output"
  }

  gost_backup() {
    BK="${BACKUP_DIR}/${SVC}-$(date +%Y%m%d-%H%M%S)-$$"
    install -d -m 0700 "$BK"
    [[ ! -e "$UNIT" ]] || cp -a "$UNIT" "${BK}/unit.service"
    [[ ! -d "$DROP" ]] || cp -a "$DROP" "${BK}/drop-in"
    [[ ! -e "$CONF" ]] || cp -a "$CONF" "${BK}/instance.json"
    local original_cfg
    original_cfg="$(systemctl show "$SVC" -p ExecStart --value 2>/dev/null | grep -oE '(/[^ ;]+\.(json|yaml|yml))' | head -1 || true)"
    if [[ -n "$original_cfg" && -f "$original_cfg" && "$original_cfg" != "$CONF" ]]; then
      cp -a "$original_cfg" "${BK}/external-config.$(basename "$original_cfg" | sed 's/[^a-zA-Z0-9_.-]/_/g')"
      printf '%s\n' "$original_cfg" > "${BK}/external-config-path.txt"
    fi
    systemctl is-enabled --quiet "$SVC" && echo 1 > "${BK}/was-enabled" || echo 0 > "${BK}/was-enabled"
    systemctl is-active --quiet "$SVC" && echo 1 > "${BK}/was-active" || echo 0 > "${BK}/was-active"
    ok "备份：${BK}"
  }

  gost_restore() {
    local b="$1"
    msg "恢复旧 systemd 单元、override 与实例配置"
    systemctl stop "$SVC" >/dev/null 2>&1 || true
    rm -f "$UNIT" "$CONF"
    rm -rf "$DROP"
    [[ ! -f "${b}/unit.service" ]] || cp -a "${b}/unit.service" "$UNIT"
    [[ ! -d "${b}/drop-in" ]] || cp -a "${b}/drop-in" "$DROP"
    [[ ! -f "${b}/instance.json" ]] || cp -a "${b}/instance.json" "$CONF"
    systemctl daemon-reload
    if [[ "$(cat "${b}/was-enabled")" == "1" ]]; then
      systemctl enable "$SVC" >/dev/null 2>&1 || true
    else
      systemctl disable "$SVC" >/dev/null 2>&1 || true
    fi
    if [[ "$(cat "${b}/was-active")" == "1" ]]; then
      systemctl start "$SVC" || warn "旧服务启动失败，请手动排查"
    fi
  }

  gost_verify() {
    sleep 2
    systemctl is-active --quiet "$SVC" || return 1
    local main_pid
    main_pid="$(systemctl show "$SVC" -p MainPID --value 2>/dev/null || echo 0)"
    [[ "$main_pid" =~ ^[0-9]+$ ]] && (( main_pid > 0 )) || return 1
    if ss -H -lntp 2>/dev/null | grep -q "pid=${main_pid}," ; then
      ss -H -lntp 2>/dev/null | grep "pid=${main_pid}," | awk '{print $4}' | grep -Eq ":${PORT}$" || return 1
    else
      ss -H -lnt | awk '{print $4}' | grep -Eq ":${PORT}$" || return 1
    fi
    ok "服务正在运行（PID=${main_pid}, User=${RUN_USER}）且 TCP 端口 ${PORT} 监听中"
  }

  gost_post_deploy_hints() {
    local scheme="$PROTO"
    [[ "$scheme" == "socks5" ]] && scheme="socks5h"
    local display_host="$BIND"
    [[ "$display_host" == "0.0.0.0" || "$display_host" == "::" ]] && display_host="<VPS_IP>"
    [[ "$display_host" == *:* && "$display_host" != \<* ]] && display_host="[${display_host}]"

    printf '\n'
    if [[ "$AUTH" == "1" ]]; then
      msg "客户端参考地址：${scheme}://${USERNAME}:******@${display_host}:${PORT}"
    else
      msg "客户端参考地址：${scheme}://${display_host}:${PORT}（无认证）"
    fi

    # 防火墙放行提醒
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi 'Status: active'; then
      if ! ufw status 2>/dev/null | grep -Eq "(^|[[:space:]])${PORT}(/tcp)?[[:space:]].*ALLOW"; then
        warn "检测到 UFW 防火墙已开启，如外部无法连接请放行：ufw allow ${PORT}/tcp"
      fi
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
      if ! firewall-cmd --list-ports 2>/dev/null | grep -qw "${PORT}/tcp"; then
        warn "检测到 firewalld 已开启，如外部无法连接请放行：firewall-cmd --permanent --add-port=${PORT}/tcp && firewall-cmd --reload"
      fi
    fi

    # 可选本机立即实测（使用 curl -K - 避免密码出现在进程命令行）
    if confirm_yn "是否通过本机立即测试该代理的出站连通性？" Y; then
      local test_host="$BIND"
      [[ "$test_host" == "0.0.0.0" ]] && test_host="127.0.0.1"
      [[ "$test_host" == "::" ]] && test_host="[::1]"
      [[ "$test_host" == *:* && "$test_host" != \[*\] ]] && test_host="[${test_host}]"
      local proxy_endpoint="${scheme}://${test_host}:${PORT}"
      local test_ip=""
      if [[ "$AUTH" == "1" ]]; then
        local enc_u enc_p
        enc_u="$(urlencode "$USERNAME")"
        enc_p="$(urlencode "$PASSWORD")"
        test_ip="$(printf 'proxy = "%s://%s:%s@%s:%s"\n' "$scheme" "$enc_u" "$enc_p" "$test_host" "$PORT" \
          | curl -fsS -K - --connect-timeout 6 --max-time 10 https://api4.ipify.org 2>/dev/null || true)"
      else
        test_ip="$(curl -fsS -x "$proxy_endpoint" --connect-timeout 6 --max-time 10 https://api4.ipify.org 2>/dev/null || true)"
      fi
      if [[ -n "$test_ip" ]]; then
        ok "代理实测成功，IPv4 出口：${test_ip}"
      else
        warn "代理实测未能获取出口 IP（请检查网络/认证或查看 journalctl -u ${SVC}）"
      fi
    fi
    PASSWORD=""
  }

  gost_deploy() {
    local existing="$1"
    gost_install_binary
    if [[ "$existing" == 0 ]]; then
      [[ ! -e "$UNIT" && ! -d "$DROP" && ! -e "$CONF" ]] || die "同名实例已经存在，请重新进入菜单选择升级/覆盖"
      if gost_port_in_use "$BIND" "$PORT"; then
        die "目标地址 ${BIND}:${PORT} 已被占用"
      fi
      if ! gost_write_config "$CONF" || ! gost_write_unit "$UNIT" || ! systemctl daemon-reload; then
        PASSWORD=""
        warn "新实例配置生成失败，清理本次文件"
        rm -f "$UNIT" "$CONF"
        systemctl daemon-reload || true
        return 1
      fi
      if ! systemctl enable --now "$SVC" || ! gost_verify; then
        PASSWORD=""
        journalctl -u "$SVC" -n 20 --no-pager || true
        warn "新部署失败，移除新生成的 unit 与配置"
        systemctl stop "$SVC" >/dev/null 2>&1 || true
        systemctl disable "$SVC" >/dev/null 2>&1 || true
        rm -f "$UNIT" "$CONF"
        systemctl daemon-reload
        return 1
      fi
      ok "新实例 ${SVC} 部署完成"
      gost_post_deploy_hints
      return 0
    fi

    local fragment
    fragment="$(systemctl show "$SVC" -p FragmentPath --value 2>/dev/null || true)"
    [[ "$fragment" == "$UNIT" ]] || die "旧服务单元路径非 ${UNIT}，拒绝覆盖：${fragment}"
    gost_backup
    msg "新认证参数来自本次交互输入；不会自动搬运旧密码。"
    confirm_yn "备份完毕，确认中断该实例现有连接并切换新版?" N || { PASSWORD=""; return 0; }
    systemctl stop "$SVC" || die "旧服务无法停止，未写入新版配置"
    rm -rf "$DROP"
    if ! gost_write_config "$CONF" || ! gost_write_unit "$UNIT" || ! systemctl daemon-reload; then
      PASSWORD=""
      warn "生成配置或重载 systemd 失败，开始回滚"
      gost_restore "$BK"
      return 1
    fi
    if systemctl enable --now "$SVC" && gost_verify; then
      ok "升级成功，回滚备份目录：${BK}"
      gost_post_deploy_hints
    else
      PASSWORD=""
      warn "新服务启动或监听检查失败，开始自动回滚"
      journalctl -u "$SVC" -n 25 --no-pager || true
      gost_restore "$BK"
      return 1
    fi
  }

  printf '\n%s========== GOST 实例管理器 ==========%s\n' "$C_BOLD" "$C_RESET"
  echo "1) 新建/升级/替换实例（交互向导，默认 v${VER}）"
  echo "2) 查看已有实例及状态"
  echo "3) 从备份目录恢复实例"
  echo "4) 停止并移除指定实例（先自动备份）"
  echo "0) 返回"
  local op choice target
  read_prompt op "请选择功能" "1" || die "终端输入中断"
  case "$op" in
    1)
      gost_config_wizard
      if [[ -e "$UNIT" || -d "$DROP" || -e "$CONF" ]]; then
        warn "发现已有 ${SVC}"
        gost_service_info
        printf '1) 备份并使用新输入配置升级/覆盖  2) 改为创建新实例  0) 取消\n'
        read_prompt choice "选择" "0" || die "终端输入中断"
        case "$choice" in
          1) gost_deploy 1 ;;
          2) PASSWORD=""; warn "请重新运行向导选择新端口/实例名；未做任何修改" ;;
          *) PASSWORD=""; msg "已取消" ;;
        esac
      else
        gost_deploy 0
      fi
      ;;
    2)
      systemctl list-units --all 'gost-*.service' --no-pager || true
      read_prompt SVC "要查看的实例名" "gost-50166" || die "终端输入中断"
      SVC="${SVC%.service}"
      gost_validate_name
      gost_paths
      gost_service_info
      journalctl -u "$SVC" -n 15 --no-pager || true
      ;;
    3)
      read_prompt SVC "要恢复的实例名" "gost-50166" || die "终端输入中断"
      SVC="${SVC%.service}"
      gost_validate_name
      gost_paths
      msg "可用备份："
      find "$BACKUP_DIR" -maxdepth 1 -type d -name "${SVC}-*" -print 2>/dev/null | sort || true
      read_prompt target "请输入完整备份目录绝对路径" "" || die "终端输入中断"
      [[ "$target" == "${BACKUP_DIR}/${SVC}-"* && -d "$target" && -f "${target}/was-active" && -f "${target}/was-enabled" ]] \
        || die "备份路径不合法"
      confirm_yn "确认停止现有实例，并从备份恢复?" N || die "已取消"
      gost_restore "$target"
      ok "恢复动作已执行，请检查服务状态和日志"
      ;;
    4)
      systemctl list-units --all 'gost-*.service' --no-pager || true
      read_prompt SVC "要停止并移除的实例名" "gost-50166" || die "终端输入中断"
      SVC="${SVC%.service}"
      gost_validate_name
      gost_paths
      [[ -e "$UNIT" || -d "$DROP" || -e "$CONF" ]] || die "未找到实例 ${SVC}"
      gost_service_info
      confirm_yn "确认备份后停止并删除实例 ${SVC}？" N || { msg "已取消"; return 0; }
      gost_backup
      systemctl stop "$SVC" >/dev/null 2>&1 || true
      systemctl disable "$SVC" >/dev/null 2>&1 || true
      rm -f "$UNIT" "$CONF"
      rm -rf "$DROP"
      systemctl daemon-reload
      ok "实例 ${SVC} 已移除（备份已保留在 ${BK}）"
      ;;
    0)
      msg "返回主菜单"
      ;;
    *)
      die "无效选择"
      ;;
  esac
}

# ==============================================================================
# 模块 7：LinuxMirrors 换源脚本
# ==============================================================================
mod_mirror() {
  require_root || return 1
  require_cmds curl || return 1
  printf '\n%s=== LinuxMirrors 一键换源 ===%s\n' "$C_BOLD" "$C_RESET"
  msg "即将拉取并运行：https://linuxmirrors.cn/main.sh"
  confirm_yn "确认继续？" Y || { msg "已取消"; return 0; }
  bash <(curl -fsSL --connect-timeout 15 https://linuxmirrors.cn/main.sh)
}

# ==============================================================================
# 模块 8：Cloudflare DDNS 安装与管理
# ==============================================================================
mod_ddns() {
  set -euo pipefail
  require_root || return 1

  local INSTALL_PATH="/usr/local/bin/cf-ddns.sh"
  local CONFIG_FILE="/etc/cf-ddns.conf"
  local SERVICE_FILE="/etc/systemd/system/cf-ddns.service"
  local TIMER_FILE="/etc/systemd/system/cf-ddns.timer"

  ddns_install_all() {
    echo "=========================================="
    echo "        Cloudflare DDNS 一键安装器"
    echo "=========================================="
    echo

    step "[1/5] 安装依赖 (curl, jq)..."
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
      if command -v apt-get >/dev/null 2>&1; then
        apt-get update
        apt-get install -y curl jq
      elif command -v dnf >/dev/null 2>&1; then
        dnf install -y curl jq
      elif command -v yum >/dev/null 2>&1; then
        yum install -y curl jq
      elif command -v apk >/dev/null 2>&1; then
        apk add curl jq
      else
        die "无法识别包管理器，请手动安装 curl jq"
      fi
    else
      ok "curl 与 jq 已安装"
    fi

    step "[2/5] 写入 DDNS 主程序 -> ${INSTALL_PATH}"
    cat > "$INSTALL_PATH" <<'SCRIPT'
#!/usr/bin/env bash
set -u

CONFIG_FILE="/etc/cf-ddns.conf"
STATE_DIR="/var/lib/cf-ddns"
STATE_FILE="${STATE_DIR}/last_state"
CF_API="https://api.cloudflare.com/client/v4"
FORCE_SYNC=0

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

TTY_FD=0
if [[ -r /dev/tty ]]; then
    exec 3</dev/tty
    TTY_FD=3
fi

shell_quote() {
    local s="$1"
    printf "'%s'" "${s//\'/\'\\\'\'}"
}

# 通过 curl -K - 从 stdin 传递认证 Header，避免 Token 出现在 ps 命令行中
cf_request() {
    local method="$1"
    local endpoint="$2"
    local data="${3:-}"
    local escaped_token="${CF_TOKEN//\\/\\\\}"
    escaped_token="${escaped_token//\"/\\\"}"

    if [[ -n "$data" ]]; then
        printf 'header = "Authorization: Bearer %s"\nheader = "Content-Type: application/json"\n' "$escaped_token" \
            | curl -fsS \
                --connect-timeout 10 \
                --max-time 20 \
                -K - \
                -X "$method" \
                "${CF_API}${endpoint}" \
                --data "$data"
    else
        printf 'header = "Authorization: Bearer %s"\nheader = "Content-Type: application/json"\n' "$escaped_token" \
            | curl -fsS \
                --connect-timeout 10 \
                --max-time 20 \
                -K - \
                -X "$method" \
                "${CF_API}${endpoint}"
    fi
}

verify_token() {
    local response
    if ! response=$(cf_request GET "/user/tokens/verify"); then
        error "无法连接 Cloudflare API"
        return 1
    fi
    if [[ "$(echo "$response" | jq -r '.success')" != "true" ]]; then
        error "Cloudflare Token 验证失败"
        echo "$response" | jq
        return 1
    fi
    success "Cloudflare Token 验证成功"
}

get_zone_id() {
    local response
    if ! response=$(cf_request GET "/zones?name=${ZONE_NAME}"); then
        error "查询 Zone 失败"
        return 1
    fi
    if [[ "$(echo "$response" | jq -r '.success')" != "true" ]]; then
        error "Cloudflare API 查询 Zone 失败"
        echo "$response" | jq
        return 1
    fi
    ZONE_ID=$(echo "$response" | jq -r '.result[0].id // empty')
    if [[ -z "$ZONE_ID" ]]; then
        error "找不到 Zone：${ZONE_NAME}"
        return 1
    fi
    success "Zone ID：${ZONE_ID}"
}

select_zone() {
    info "正在从 Cloudflare 读取可用域名列表..."
    local response=""
    if response=$(cf_request GET "/zones?status=active&per_page=50" 2>/dev/null) \
        && [[ "$(echo "$response" | jq -r '.success // false')" == "true" ]]; then
        local count
        count=$(echo "$response" | jq -r '.result | length')
        if [[ "$count" == "0" ]]; then
            response=$(cf_request GET "/zones?per_page=50" 2>/dev/null || true)
        fi
    else
        response=""
    fi

    local zone_ids=() zone_names=() zid zname
    if [[ -n "$response" ]] && [[ "$(echo "$response" | jq -r '.success // false')" == "true" ]]; then
        while IFS=$'\t' read -r zid zname; do
            [[ -n "$zid" && -n "$zname" ]] || continue
            zone_ids+=("$zid")
            zone_names+=("$zname")
        done < <(echo "$response" | jq -r '.result[] | "\(.id)\t\(.name)"')
    fi

    if (( ${#zone_names[@]} > 0 )); then
        echo
        echo "检测到以下 Cloudflare 域名："
        local i
        for i in "${!zone_names[@]}"; do
            printf '  %d) %s\n' "$((i + 1))" "${zone_names[$i]}"
        done
        echo "  0) 手动输入根域名"

        local pick
        while true; do
            IFS= read -r -u "$TTY_FD" -p "请选择根域名 [1]: " pick || exit 1
            pick="${pick:-1}"
            if [[ "$pick" == "0" ]]; then
                break
            elif [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#zone_names[@]} )); then
                ZONE_ID="${zone_ids[$((pick - 1))]}"
                ZONE_NAME="${zone_names[$((pick - 1))]}"
                success "已选择域名：${ZONE_NAME}（Zone ID：${ZONE_ID}）"
                return 0
            else
                warn "请输入 0 到 ${#zone_names[@]} 之间的数字"
            fi
        done
    else
        warn "未能自动获取域名列表（可能是 Token 权限限制或账号下暂无 Zone），切换为手动输入。"
    fi

    echo
    IFS= read -r -u "$TTY_FD" -p "请输入根域名，例如 leoknox.de: " ZONE_NAME || exit 1
    while [[ -z "$ZONE_NAME" ]]; do
        IFS= read -r -u "$TTY_FD" -p "不能为空，请重新输入: " ZONE_NAME || exit 1
    done
    get_zone_id
}

default_host_prefix() {
    local h
    h="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"
    h="$(printf '%s' "$h" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//')"
    if [[ -z "$h" || "$h" == "localhost" ]]; then
        printf ''
    else
        printf '%s' "$h"
    fi
}

resolve_record_name() {
    local input="$1" zone="$2"
    input="$(printf '%s' "$input" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    input="${input%.}"
    zone="$(printf '%s' "$zone" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    zone="${zone%.}"

    if [[ -z "$input" ]]; then
        return 1
    elif [[ "$input" == "@" || "$input" == "$zone" ]]; then
        printf '%s' "$zone"
    elif [[ "$input" == *".${zone}" ]]; then
        printf '%s' "$input"
    else
        printf '%s.%s' "$input" "$zone"
    fi
}

get_ipv4() {
    local ip
    ip="$(curl -4 -fsS --connect-timeout 5 --max-time 10 https://api4.ipify.org 2>/dev/null \
        || curl -4 -fsS --connect-timeout 5 --max-time 10 https://ip.sb 2>/dev/null \
        || true)"
    printf '%s' "$ip" | tr -d '[:space:]'
}

get_ipv6() {
    local ip
    ip="$(curl -6 -fsS --connect-timeout 5 --max-time 10 https://api6.ipify.org 2>/dev/null \
        || curl -6 -fsS --connect-timeout 5 --max-time 10 https://ip.sb 2>/dev/null \
        || true)"
    printf '%s' "$ip" | tr -d '[:space:]'
}

valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.' o1 o2 o3 o4
    read -r o1 o2 o3 o4 <<< "$ip"
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

valid_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]]
}

load_state() {
    LAST_RECORD=""
    LAST_PROXIED=""
    LAST_IPV4=""
    LAST_IPV6=""
    if [[ -f "$STATE_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$STATE_FILE"
    fi
}

save_state() {
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"
    {
        printf 'LAST_RECORD=%s\n'  "$(shell_quote "$RECORD_NAME")"
        printf 'LAST_PROXIED=%s\n' "$(shell_quote "$PROXIED")"
        printf 'LAST_IPV4=%s\n'    "$(shell_quote "${NEW_LAST_IPV4:-}")"
        printf 'LAST_IPV6=%s\n'    "$(shell_quote "${NEW_LAST_IPV6:-}")"
    } > "$STATE_FILE"
    chmod 600 "$STATE_FILE"
}

update_record() {
    local type="$1"
    local ip="$2"

    info "检查 ${type}：${RECORD_NAME}"

    local response
    if ! response=$(cf_request GET "/zones/${ZONE_ID}/dns_records?type=${type}&name=${RECORD_NAME}"); then
        error "查询 ${type} 记录失败"
        return 1
    fi

    if [[ "$(echo "$response" | jq -r '.success')" != "true" ]]; then
        error "Cloudflare 返回错误"
        echo "$response" | jq
        return 1
    fi

    local record_id old_ip old_proxied
    record_id=$(echo "$response" | jq -r '.result[0].id // empty')
    old_ip=$(echo "$response" | jq -r '.result[0].content // empty')
    old_proxied=$(echo "$response" | jq -r '.result[0].proxied // empty')

    local payload
    payload=$(jq -n \
        --arg type "$type" \
        --arg name "$RECORD_NAME" \
        --arg content "$ip" \
        --argjson proxied "$PROXIED" \
        '{
            type: $type,
            name: $name,
            content: $content,
            ttl: 1,
            proxied: $proxied
        }')

    if [[ -z "$record_id" ]]; then
        warn "${type} 记录不存在，正在创建"
        local create_response
        if ! create_response=$(cf_request POST "/zones/${ZONE_ID}/dns_records" "$payload"); then
            error "${type} 创建失败"
            return 1
        fi
        if [[ "$(echo "$create_response" | jq -r '.success')" == "true" ]]; then
            success "${type} 创建成功：${RECORD_NAME} -> ${ip} (proxied=${PROXIED})"
        else
            error "${type} 创建失败"
            echo "$create_response" | jq
            return 1
        fi
        return 0
    fi

    if [[ "$old_ip" == "$ip" && "$old_proxied" == "$PROXIED" ]]; then
        success "${type} 远端无变化：${ip} (proxied=${PROXIED})"
        return 0
    fi

    info "${type} 发生变化：${old_ip} (proxied=${old_proxied}) -> ${ip} (proxied=${PROXIED})"

    local update_response
    if ! update_response=$(cf_request PUT "/zones/${ZONE_ID}/dns_records/${record_id}" "$payload"); then
        error "${type} 更新失败"
        return 1
    fi

    if [[ "$(echo "$update_response" | jq -r '.success')" == "true" ]]; then
        success "${type} 更新成功：${RECORD_NAME} -> ${ip} (proxied=${PROXIED})"
    else
        error "${type} 更新失败"
        echo "$update_response" | jq
        return 1
    fi
}

setup_config() {
    echo
    echo "=========================================="
    echo "        Cloudflare DDNS 配置向导"
    echo "=========================================="
    echo
    echo "Cloudflare API Token 建议权限："
    echo "  Zone -> DNS -> Edit"
    echo "  Zone -> Zone -> Read"
    echo
    echo "Zone Resources 建议只授权你要用的域名。"
    echo

    while true; do
        IFS= read -r -s -u "$TTY_FD" -p "请输入 Cloudflare API Token: " CF_TOKEN || exit 1
        echo
        [[ -n "$CF_TOKEN" ]] || { warn "Token 不能为空"; continue; }
        if verify_token; then
            break
        fi
    done

    select_zone || exit 1

    echo
    local host_prefix default_record="" raw_record
    host_prefix="$(default_host_prefix)"
    [[ -n "$host_prefix" ]] && default_record="${host_prefix}.${ZONE_NAME}"
    echo "子域名可直接输入前缀（如 hkbn -> hkbn.${ZONE_NAME}），输入 @ 使用根域名。"
    while true; do
        if [[ -n "$host_prefix" ]]; then
            IFS= read -r -u "$TTY_FD" -p "请输入 DDNS 子域名前缀或完整域名 [默认: ${default_record}]: " raw_record || exit 1
            raw_record="${raw_record:-$default_record}"
        else
            IFS= read -r -u "$TTY_FD" -p "请输入 DDNS 子域名前缀或完整域名: " raw_record || exit 1
        fi
        if RECORD_NAME="$(resolve_record_name "$raw_record" "$ZONE_NAME")" && [[ -n "$RECORD_NAME" ]]; then
            break
        fi
        warn "域名不能为空，请重新输入"
    done
    info "目标 DDNS 域名：${RECORD_NAME}"

    echo
    echo "请选择记录类型："
    echo "  1) IPv4 / A"
    echo "  2) IPv6 / AAAA"
    echo "  3) IPv4 + IPv6"

    local choice
    while true; do
        IFS= read -r -u "$TTY_FD" -p "请选择 [1-3]: " choice || exit 1
        case "$choice" in
            1) ENABLE_IPV4=true;  ENABLE_IPV6=false; break ;;
            2) ENABLE_IPV4=false; ENABLE_IPV6=true;  break ;;
            3) ENABLE_IPV4=true;  ENABLE_IPV6=true;  break ;;
            *) warn "请输入 1、2 或 3" ;;
        esac
    done

    echo
    echo "Cloudflare 橙云代理："
    echo "SSH / VPS / 面板 / 非 HTTP 服务建议选择 N"
    echo

    local proxy
    IFS= read -r -u "$TTY_FD" -p "是否启用 Cloudflare Proxy？[y/N]: " proxy || exit 1
    proxy=${proxy:-N}
    if [[ "$proxy" =~ ^[Yy]$ ]]; then
        PROXIED=true
    else
        PROXIED=false
    fi

    {
        printf 'CF_TOKEN=%s\n'    "$(shell_quote "$CF_TOKEN")"
        printf 'ZONE_NAME=%s\n'   "$(shell_quote "$ZONE_NAME")"
        printf 'ZONE_ID=%s\n'     "$(shell_quote "$ZONE_ID")"
        printf 'RECORD_NAME=%s\n' "$(shell_quote "$RECORD_NAME")"
        printf 'ENABLE_IPV4=%s\n' "${ENABLE_IPV4}"
        printf 'ENABLE_IPV6=%s\n' "${ENABLE_IPV6}"
        printf 'PROXIED=%s\n'     "${PROXIED}"
    } > "$CONFIG_FILE"

    chmod 600 "$CONFIG_FILE"
    rm -f "$STATE_FILE"
    success "配置已保存：${CONFIG_FILE}"
}

run_ddns() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        setup_config
    fi

    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    load_state

    local NEW_LAST_IPV4="$LAST_IPV4"
    local NEW_LAST_IPV6="$LAST_IPV6"
    local state_dirty=0
    local had_err=0

    echo
    info "开始 DDNS 检查：${RECORD_NAME}"

    if [[ "$ENABLE_IPV4" == "true" ]]; then
        IPV4=$(get_ipv4)
        if [[ -n "$IPV4" ]] && valid_ipv4 "$IPV4"; then
            info "公网 IPv4：${IPV4}"
            if (( FORCE_SYNC == 0 )) && [[ "$LAST_RECORD" == "$RECORD_NAME" && "$LAST_PROXIED" == "$PROXIED" && "$LAST_IPV4" == "$IPV4" ]]; then
                success "A 记录本地缓存一致（${IPV4}），跳过 Cloudflare API 请求"
            else
                if update_record "A" "$IPV4"; then
                    NEW_LAST_IPV4="$IPV4"
                    state_dirty=1
                else
                    had_err=1
                fi
            fi
        else
            warn "未检测到有效公网 IPv4"
        fi
    fi

    if [[ "$ENABLE_IPV6" == "true" ]]; then
        IPV6=$(get_ipv6)
        if [[ -n "$IPV6" ]] && valid_ipv6 "$IPV6"; then
            info "公网 IPv6：${IPV6}"
            if (( FORCE_SYNC == 0 )) && [[ "$LAST_RECORD" == "$RECORD_NAME" && "$LAST_PROXIED" == "$PROXIED" && "$LAST_IPV6" == "$IPV6" ]]; then
                success "AAAA 记录本地缓存一致（${IPV6}），跳过 Cloudflare API 请求"
            else
                if update_record "AAAA" "$IPV6"; then
                    NEW_LAST_IPV6="$IPV6"
                    state_dirty=1
                else
                    had_err=1
                fi
            fi
        else
            warn "未检测到有效公网 IPv6"
        fi
    fi

    if (( state_dirty == 1 )); then
        save_state
    fi

    if (( had_err == 0 )); then
        success "DDNS 检查完成"
    else
        error "DDNS 检查存在失败项"
        return 1
    fi
}

if [[ "${CF_DDNS_SOURCE_ONLY:-0}" != "1" ]]; then
    case "${1:-}" in
        --reset)
            rm -f "$CONFIG_FILE" "$STATE_FILE"
            FORCE_SYNC=1
            setup_config
            run_ddns
            ;;
        --configure)
            rm -f "$CONFIG_FILE" "$STATE_FILE"
            setup_config
            ;;
        --force)
            FORCE_SYNC=1
            run_ddns
            ;;
        *)
            run_ddns
            ;;
    esac
fi
SCRIPT

    chmod 755 "$INSTALL_PATH"

    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      step "[3/5] 写入 systemd service..."
      cat > "$SERVICE_FILE" <<EOF_SERVICE
[Unit]
Description=Cloudflare DDNS Update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
TimeoutStartSec=60
ExecStart=${INSTALL_PATH}
EOF_SERVICE

      step "[4/5] 写入 systemd timer..."
      cat > "$TIMER_FILE" <<'EOF_TIMER'
[Unit]
Description=Run Cloudflare DDNS every 5 minutes

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
AccuracySec=15s
Persistent=true
Unit=cf-ddns.service

[Install]
WantedBy=timers.target
EOF_TIMER

      step "[5/5] 启用 systemd timer..."
      systemctl daemon-reload
      systemctl enable --now cf-ddns.timer
    else
      step "[3/5] 非 systemd 环境（如 Alpine OpenRC），改为配置 cron 每 5 分钟执行..."
      local cron_line="*/5 * * * * ${INSTALL_PATH} >> /var/log/cf-ddns.log 2>&1"
      local cur_cron
      cur_cron="$(crontab -l 2>/dev/null | grep -v "${INSTALL_PATH}" || true)"
      {
        [[ -n "$cur_cron" ]] && printf '%s\n' "$cur_cron"
        printf '%s\n' "$cron_line"
      } | crontab -
      if command -v rc-update >/dev/null 2>&1 && [[ -x /etc/init.d/crond ]]; then
        rc-update add crond default >/dev/null 2>&1 || true
        rc-service crond start >/dev/null 2>&1 || true
      fi
      ok "已写入 root crontab（日志输出到 /var/log/cf-ddns.log）"
    fi

    echo
    echo "=========================================="
    echo "现在开始首次配置"
    echo "=========================================="
    "$INSTALL_PATH" --force

    echo
    ok "Cloudflare DDNS 安装完成！"
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      echo "常用命令：cf-ddns.sh | cf-ddns.sh --force | cf-ddns.sh --reset | systemctl status cf-ddns.timer | journalctl -u cf-ddns.service"
    else
      echo "常用命令：cf-ddns.sh | cf-ddns.sh --force | cf-ddns.sh --reset | crontab -l | tail -n 30 /var/log/cf-ddns.log"
    fi
  }

  printf '\n%s=== Cloudflare DDNS 管理 ===%s\n' "$C_BOLD" "$C_RESET"
  if [[ -x "$INSTALL_PATH" ]]; then
    echo "检测到已安装：${INSTALL_PATH}"
    echo "1) 立即执行一次 DDNS 强制同步（--force）"
    echo "2) 重新配置（--reset）"
    echo "3) 查看定时任务状态与最近日志"
    echo "4) 重新安装/升级主程序与定时任务"
    echo "0) 返回"
    local op
    read_prompt op "请选择操作" "1" || return 1
    case "$op" in
      1) "$INSTALL_PATH" --force ;;
      2) "$INSTALL_PATH" --reset ;;
      3)
        if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
          systemctl --no-pager status cf-ddns.timer || true
          printf '\n'
          journalctl -u cf-ddns.service -n 20 --no-pager || true
        else
          echo "[crontab]"
          crontab -l 2>/dev/null | grep -F "$INSTALL_PATH" || echo "（未找到 cron 条目）"
          echo
          echo "[/var/log/cf-ddns.log 最近 20 行]"
          tail -n 20 /var/log/cf-ddns.log 2>/dev/null || echo "（暂无日志）"
        fi
        ;;
      4) ddns_install_all ;;
      0) msg "返回主菜单" ;;
      *) err "无效选择"; return 1 ;;
    esac
  else
    ddns_install_all
  fi
}

# ==============================================================================
# 模块 9：终端代理引导式配置（v3.1：凭据 600 独立落盘 + 动态状态 + 准确出口测试）
# ==============================================================================
mod_proxy() {
  printf '\n%s==============================================%s\n' "$C_BOLD" "$C_RESET"
  printf '%s          终端代理一键配置工具 v3.1%s\n' "$C_BOLD" "$C_RESET"
  printf '%s==============================================%s\n\n' "$C_BOLD" "$C_RESET"

  if ! command -v curl >/dev/null 2>&1; then
    warn "未检测到 curl。代理配置仍可继续，但测试功能不可用。"
  fi

  # 若在 sudo 下运行，支持优先写入原普通用户 HOME，避免误写 /root
  local TARGET_USER="" TARGET_HOME="${HOME}" TARGET_SHELL="${SHELL:-}"
  if [[ "${EUID:-$(id -u)}" -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    local sudo_home="" sudo_shell=""
    if command -v getent >/dev/null 2>&1; then
      sudo_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
      sudo_shell="$(getent passwd "$SUDO_USER" | cut -d: -f7)"
    else
      sudo_home="$(eval echo "~${SUDO_USER}" 2>/dev/null || true)"
    fi
    if [[ -n "$sudo_home" && -d "$sudo_home" ]]; then
      echo "检测到当前通过 sudo 运行（原用户：${SUDO_USER}）："
      echo "1) 配置原用户 ${SUDO_USER} (${sudo_home})"
      echo "2) 配置 root (${HOME})"
      local user_choice
      read_prompt user_choice "请选择写入目标用户" "1" || return 1
      if [[ "$user_choice" == "1" ]]; then
        TARGET_USER="$SUDO_USER"
        TARGET_HOME="$sudo_home"
        [[ -n "$sudo_shell" ]] && TARGET_SHELL="$sudo_shell"
      fi
    fi
  fi

  local CURRENT_SHELL RC_FILE
  case "$TARGET_SHELL" in
    */zsh)  CURRENT_SHELL="zsh";  RC_FILE="${TARGET_HOME}/.zshrc" ;;
    */bash) CURRENT_SHELL="bash"; RC_FILE="${TARGET_HOME}/.bashrc" ;;
    *)
      if [[ -n "${ZSH_VERSION:-}" ]]; then
        CURRENT_SHELL="zsh"; RC_FILE="${TARGET_HOME}/.zshrc"
      elif [[ -n "${BASH_VERSION:-}" ]]; then
        CURRENT_SHELL="bash"; RC_FILE="${TARGET_HOME}/.bashrc"
      else
        CURRENT_SHELL="unknown"; RC_FILE="${TARGET_HOME}/.profile"
      fi
      ;;
  esac

  local ENV_DIR="${TARGET_HOME}/.config/terminal-proxy"
  local ENV_FILE="${ENV_DIR}/env"
  local START_MARKER="# >>> TERMINAL_PROXY_V3_MANAGED >>>"
  local END_MARKER="# <<< TERMINAL_PROXY_V3_MANAGED <<<"

  fix_owner() {
    if [[ -n "$TARGET_USER" ]]; then
      chown -R "${TARGET_USER}:$(id -gn "$TARGET_USER" 2>/dev/null || echo "$TARGET_USER")" "$@" 2>/dev/null || true
    fi
  }

  remove_old_block() {
    if [[ ! -f "$RC_FILE" ]]; then
      touch "$RC_FILE"
      fix_owner "$RC_FILE"
      return
    fi
    local tmp_file
    tmp_file="$(mktemp)"
    awk -v start="$START_MARKER" -v end="$END_MARKER" '
      $0 == start { skip = 1; next }
      $0 == end   { skip = 0; next }
      !skip       { print }
    ' "$RC_FILE" > "$tmp_file"
    cat "$tmp_file" > "$RC_FILE"
    rm -f "$tmp_file"
    fix_owner "$RC_FILE"
  }

  write_proxy_env_file() {
    local q_url="$1" q_no_proxy="$2"
    mkdir -p "$ENV_DIR"
    chmod 700 "$ENV_DIR"
    cat > "$ENV_FILE" <<ENVEOF
# Terminal Proxy v3.1 credentials (mode 600, auto-generated by ops.sh)
TERMINAL_PROXY_URL=${q_url}
TERMINAL_NO_PROXY=${q_no_proxy}
ENVEOF
    chmod 600 "$ENV_FILE"
    fix_owner "$ENV_DIR"
  }

  echo "检测到 Shell: ${CURRENT_SHELL}，配置文件: ${RC_FILE}"
  echo "凭据独立文件: ${ENV_FILE}（权限 600）"
  echo "1) 配置/更新终端代理"
  echo "2) 清理 ${RC_FILE} 中的代理配置块与凭据文件"
  echo "0) 返回"
  local entry_op
  read_prompt entry_op "请选择" "1" || return 1
  if [[ "$entry_op" == "0" ]]; then
    msg "返回主菜单"
    return 0
  elif [[ "$entry_op" == "2" ]]; then
    remove_old_block
    rm -f "$ENV_FILE"
    ok "已从 ${RC_FILE} 移除终端代理配置块并删除 ${ENV_FILE}，请执行 source \"${RC_FILE}\" 或重开终端。"
    return 0
  elif [[ "$entry_op" != "1" ]]; then
    err "无效选择"
    return 1
  fi

  local PROXY_HOST RAW_PROXY_HOST PROXY_HOST_TYPE PROXY_HOST_URL
  read_prompt PROXY_HOST "请输入代理服务器 IP / IPv6 / 域名" "192.168.31.134" || return 1
  [[ -n "$PROXY_HOST" ]] || { err "代理服务器地址不能为空。"; return 1; }

  RAW_PROXY_HOST="$PROXY_HOST"
  if [[ "$RAW_PROXY_HOST" == \[*\] ]]; then
    RAW_PROXY_HOST="${RAW_PROXY_HOST#[}"
    RAW_PROXY_HOST="${RAW_PROXY_HOST%]}"
  fi

  if [[ "$RAW_PROXY_HOST" == *:* ]]; then
    PROXY_HOST_TYPE="IPv6"
    PROXY_HOST_URL="[${RAW_PROXY_HOST}]"
  elif is_valid_ipv4 "$RAW_PROXY_HOST"; then
    PROXY_HOST_TYPE="IPv4"
    PROXY_HOST_URL="$RAW_PROXY_HOST"
  else
    PROXY_HOST_TYPE="域名"
    PROXY_HOST_URL="$RAW_PROXY_HOST"
  fi

  local PROXY_PORT
  printf '\n'
  read_prompt PROXY_PORT "请输入代理端口" "10808" || return 1
  if [[ ! "$PROXY_PORT" =~ ^[0-9]+$ ]] || (( 10#$PROXY_PORT < 1 || 10#$PROXY_PORT > 65535 )); then
    err "端口必须是 1-65535 之间的数字。"
    return 1
  fi
  PROXY_PORT=$((10#$PROXY_PORT))

  printf '\n请选择代理协议：\n'
  echo "1) SOCKS5h   推荐，域名由代理端解析"
  echo "2) SOCKS5    域名通常由本机解析"
  echo "3) HTTP"
  local PROTOCOL_CHOICE PROTOCOL
  read_prompt PROTOCOL_CHOICE "选择 [1/2/3]" "1" || return 1
  case "$PROTOCOL_CHOICE" in
    1) PROTOCOL="socks5h" ;;
    2) PROTOCOL="socks5" ;;
    3) PROTOCOL="http" ;;
    *) err "无效的协议选择。"; return 1 ;;
  esac

  local AUTH_PART="" DISPLAY_PROXY_URL="" PROXY_USER="" PROXY_PASS=""
  printf '\n'
  if confirm_yn "代理是否需要用户名/密码认证？" N; then
    read_prompt PROXY_USER "请输入代理用户名" "" || return 1
    [[ -n "$PROXY_USER" ]] || { err "代理用户名不能为空。"; return 1; }
    read_secret PROXY_PASS "请输入代理密码" || return 1
    [[ -n "$PROXY_PASS" ]] || { err "代理密码不能为空。"; return 1; }

    local ENCODED_USER ENCODED_PASS
    ENCODED_USER="$(urlencode "$PROXY_USER")"
    ENCODED_PASS="$(urlencode "$PROXY_PASS")"
    AUTH_PART="${ENCODED_USER}:${ENCODED_PASS}@"
    DISPLAY_PROXY_URL="${PROTOCOL}://${PROXY_USER}:******@${PROXY_HOST_URL}:${PROXY_PORT}"
  else
    DISPLAY_PROXY_URL="${PROTOCOL}://${PROXY_HOST_URL}:${PROXY_PORT}"
  fi

  local PROXY_URL="${PROTOCOL}://${AUTH_PART}${PROXY_HOST_URL}:${PROXY_PORT}"

  local DEFAULT_NO_PROXY="localhost,127.0.0.1,::1" NO_PROXY_VALUE
  printf '\n'
  read_prompt NO_PROXY_VALUE "NO_PROXY" "$DEFAULT_NO_PROXY" || return 1

  printf '\n==============================================\n'
  echo "                 配置预览"
  printf '==============================================\n\n'
  echo "主机类型  : ${PROXY_HOST_TYPE}"
  echo "代理主机  : ${PROXY_HOST_URL}"
  echo "代理端口  : ${PROXY_PORT}"
  echo "代理协议  : ${PROTOCOL}"
  echo "代理 URL  : ${DISPLAY_PROXY_URL}"
  echo "NO_PROXY  : ${NO_PROXY_VALUE}"
  echo "当前 Shell: ${CURRENT_SHELL}"
  echo "配置文件  : ${RC_FILE}"
  echo "凭据文件  : ${ENV_FILE} (600)"

  apply_proxy_local() {
    export http_proxy="$PROXY_URL" https_proxy="$PROXY_URL" all_proxy="$PROXY_URL"
    export HTTP_PROXY="$PROXY_URL" HTTPS_PROXY="$PROXY_URL" ALL_PROXY="$PROXY_URL"
    export no_proxy="$NO_PROXY_VALUE" NO_PROXY="$NO_PROXY_VALUE"
  }

  local Q_PROXY_URL Q_NO_PROXY Q_ENV_FILE
  Q_PROXY_URL="$(shell_quote_single "$PROXY_URL")"
  Q_NO_PROXY="$(shell_quote_single "$NO_PROXY_VALUE")"
  Q_ENV_FILE="$(shell_quote_single "$ENV_FILE")"

  printf '\n请选择配置方式：\n'
  echo "1) 仅输出当前终端临时生效命令（不改配置文件）"
  echo "2) 写入配置文件，永久开启代理（密码存于 600 独立文件）"
  echo "3) 添加快捷命令 proxy_on / proxy_off / proxy_status / proxy_test（密码存于 600 独立文件）"
  local MODE_CHOICE
  read_prompt MODE_CHOICE "选择 [1/2/3]" "3" || return 1

  case "$MODE_CHOICE" in
    1)
      apply_proxy_local
      printf '\n'
      ok "已在本脚本环境临时应用代理（可用于下方立即测试）。"
      warn "因脚本运行在子进程中，若要在当前终端生效，请复制执行："
      printf '\n'
      printf 'export http_proxy=%s https_proxy=%s all_proxy=%s HTTP_PROXY=%s HTTPS_PROXY=%s ALL_PROXY=%s no_proxy=%s NO_PROXY=%s\n' \
        "$Q_PROXY_URL" "$Q_PROXY_URL" "$Q_PROXY_URL" "$Q_PROXY_URL" "$Q_PROXY_URL" "$Q_PROXY_URL" "$Q_NO_PROXY" "$Q_NO_PROXY"
      ;;

    2)
      write_proxy_env_file "$Q_PROXY_URL" "$Q_NO_PROXY"
      remove_old_block
      cat >> "$RC_FILE" <<BLOCK

${START_MARKER}
# Terminal Proxy v3.1 (auto-generated by ops.sh)
if [ -r ${Q_ENV_FILE} ]; then
    . ${Q_ENV_FILE}
    export http_proxy="\$TERMINAL_PROXY_URL" https_proxy="\$TERMINAL_PROXY_URL" all_proxy="\$TERMINAL_PROXY_URL"
    export HTTP_PROXY="\$TERMINAL_PROXY_URL" HTTPS_PROXY="\$TERMINAL_PROXY_URL" ALL_PROXY="\$TERMINAL_PROXY_URL"
    export no_proxy="\$TERMINAL_NO_PROXY" NO_PROXY="\$TERMINAL_NO_PROXY"
    unset TERMINAL_PROXY_URL TERMINAL_NO_PROXY
fi
${END_MARKER}
BLOCK
      fix_owner "$RC_FILE"
      apply_proxy_local
      printf '\n'
      ok "代理凭据已写入：${ENV_FILE} (600)"
      ok "自动加载块已写入：${RC_FILE}"
      echo "请运行：source \"${RC_FILE}\" 或重新打开终端。"
      ;;

    3)
      write_proxy_env_file "$Q_PROXY_URL" "$Q_NO_PROXY"
      remove_old_block
      cat >> "$RC_FILE" <<BLOCK

${START_MARKER}
# Terminal Proxy v3.1 (auto-generated by ops.sh)
_proxy_mask_url() {
    printf '%s' "\$1" | sed -E 's#^([a-zA-Z0-9+.-]+://)([^/@:]+):([^/@]*)@#\\1\\2:******@#'
}

proxy_on() {
    if [ ! -r ${Q_ENV_FILE} ]; then
        echo "[✗] 未找到代理凭据文件：${ENV_FILE}" >&2
        return 1
    fi
    . ${Q_ENV_FILE}
    export http_proxy="\$TERMINAL_PROXY_URL" https_proxy="\$TERMINAL_PROXY_URL" all_proxy="\$TERMINAL_PROXY_URL"
    export HTTP_PROXY="\$TERMINAL_PROXY_URL" HTTPS_PROXY="\$TERMINAL_PROXY_URL" ALL_PROXY="\$TERMINAL_PROXY_URL"
    export no_proxy="\$TERMINAL_NO_PROXY" NO_PROXY="\$TERMINAL_NO_PROXY"
    local masked
    masked="\$(_proxy_mask_url "\$TERMINAL_PROXY_URL")"
    unset TERMINAL_PROXY_URL TERMINAL_NO_PROXY
    echo "========================================"
    echo "终端代理已开启"
    printf '代理: %s\n' "\$masked"
    echo "========================================"
}

proxy_off() {
    unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY
    echo "终端代理已关闭"
}

proxy_status() {
    echo
    echo "========================================"
    echo "              代理状态"
    echo "========================================"
    local active_url="\${ALL_PROXY:-\${all_proxy:-\${HTTPS_PROXY:-\${https_proxy:-\${HTTP_PROXY:-\${http_proxy:-}}}}}}"
    if [ -n "\$active_url" ]; then
        echo "状态       : ON"
        printf '当前代理   : %s\n' "\$(_proxy_mask_url "\$active_url")"
        echo
        echo "http_proxy : \${http_proxy:+已设置}"
        echo "https_proxy: \${https_proxy:+已设置}"
        echo "all_proxy  : \${all_proxy:+已设置}"
        echo "HTTP_PROXY : \${HTTP_PROXY:+已设置}"
        echo "HTTPS_PROXY: \${HTTPS_PROXY:+已设置}"
        echo "ALL_PROXY  : \${ALL_PROXY:+已设置}"
        echo
        echo "NO_PROXY   : \${NO_PROXY:-\${no_proxy:-未设置}}"
    else
        echo "状态       : OFF"
    fi
    echo "========================================"
}

proxy_test() {
    echo
    echo "========================================"
    echo "              代理测试"
    echo "========================================"
    echo
    if ! command -v curl >/dev/null 2>&1; then
        echo "[失败] 系统没有安装 curl"
        return 1
    fi
    local HTTP_CODE EXIT_IP IPV4_IP IPV6_IP
    echo "[1] 测试 HTTPS 连通性..."
    HTTP_CODE=\$(curl -sS -o /dev/null -w "%{http_code}" --connect-timeout 5 --max-time 10 https://www.google.com 2>/dev/null || true)
    case "\$HTTP_CODE" in
        200|204|301|302|307|308)
            echo "[成功] Google 可访问，HTTP \$HTTP_CODE"
            ;;
        *)
            echo "[失败] Google 测试失败，HTTP \${HTTP_CODE:-无响应}"
            ;;
    esac
    echo
    echo "[2] 查询默认出口 IP..."
    EXIT_IP=\$(curl -fsS --connect-timeout 5 --max-time 10 https://api64.ipify.org 2>/dev/null || true)
    echo "出口 IP: \${EXIT_IP:-无法获取}"
    echo
    echo "[3] 测试代理 IPv4 出口（纯 A 域名，不限制本机连代理协议族）..."
    IPV4_IP=\$(curl -fsS --connect-timeout 5 --max-time 10 https://api4.ipify.org 2>/dev/null || true)
    echo "IPv4 出口: \${IPV4_IP:-不可用}"
    echo
    echo "[4] 测试代理 IPv6 出口（纯 AAAA 域名，不限制本机连代理协议族）..."
    IPV6_IP=\$(curl -fsS --connect-timeout 5 --max-time 10 https://api6.ipify.org 2>/dev/null || true)
    echo "IPv6 出口: \${IPV6_IP:-不可用}"
    echo
    echo "========================================"
}
${END_MARKER}
BLOCK
      fix_owner "$RC_FILE"
      apply_proxy_local
      printf '\n'
      ok "代理凭据已写入：${ENV_FILE} (600)"
      ok "快捷代理命令已写入：${RC_FILE}"
      echo "先执行：source \"${RC_FILE}\""
      echo "之后可使用：proxy_on | proxy_off | proxy_status | proxy_test"
      ;;

    *)
      err "无效选择。"
      return 1
      ;;
  esac

  printf '\n----------------------------------------------\n'
  if confirm_yn "是否立即测试代理？" Y; then
    if ! command -v curl >/dev/null 2>&1; then
      err "系统没有 curl，无法执行测试。"
    else
      local http_code exit_ip ipv4_ip ipv6_ip
      printf '\n'
      msg "测试 HTTPS 连通性..."
      http_code="$(curl -sS -o /dev/null -w "%{http_code}" --connect-timeout 5 --max-time 10 https://www.google.com 2>/dev/null || true)"
      if [[ "$http_code" =~ ^(200|204|301|302|307|308)$ ]]; then
        ok "Google 连通成功，HTTP ${http_code}"
      else
        err "Google 连接失败，HTTP ${http_code:-无响应}"
      fi

      printf '\n'
      msg "查询默认出口 IP..."
      exit_ip="$(curl -fsS --connect-timeout 5 --max-time 10 https://api64.ipify.org 2>/dev/null || true)"
      [[ -n "$exit_ip" ]] && ok "默认出口 IP: ${exit_ip}" || err "无法获取默认出口 IP"

      # 不传 -4 / -6，避免把“本机连代理那一跳”锁死，改用纯 A / 纯 AAAA 端点测代理真实出口
      printf '\n'
      msg "测试代理 IPv4 出口..."
      ipv4_ip="$(curl -fsS --connect-timeout 5 --max-time 10 https://api4.ipify.org 2>/dev/null || true)"
      [[ -n "$ipv4_ip" ]] && ok "IPv4 出口: ${ipv4_ip}" || warn "IPv4 出口不可用"

      printf '\n'
      msg "测试代理 IPv6 出口..."
      ipv6_ip="$(curl -fsS --connect-timeout 5 --max-time 10 https://api6.ipify.org 2>/dev/null || true)"
      [[ -n "$ipv6_ip" ]] && ok "IPv6 出口: ${ipv6_ip}" || warn "IPv6 出口不可用"
    fi
  fi
}

# ==============================================================================
# 模块 10：安装 Docker
# ==============================================================================
mod_docker() {
  set -e
  require_root || return 1
  printf '\n%s=== 安装 Docker ===%s\n' "$C_BOLD" "$C_RESET"

  install_docker_pkg() {
    if is_alpine && command -v apk >/dev/null 2>&1; then
      step "检测到 Alpine Linux，使用 apk 安装 docker 与 docker-cli-compose..."
      apk add --no-cache docker docker-cli-compose
    else
      require_cmds curl || return 1
      curl -fsSL --connect-timeout 15 https://get.docker.com | sh
    fi
  }

  if command -v docker >/dev/null 2>&1; then
    ok "已检测到 Docker: $(docker --version 2>/dev/null || true)"
    if confirm_yn "是否仍要重新安装/升级 Docker？" N; then
      install_docker_pkg
    fi
  else
    if is_alpine; then
      confirm_yn "确认在 Alpine 上通过 apk 安装 Docker？" Y || { msg "已取消"; return 0; }
    else
      confirm_yn "确认通过官方脚本 https://get.docker.com 安装 Docker？" Y || { msg "已取消"; return 0; }
    fi
    install_docker_pkg
  fi

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl enable --now docker || warn "启用 docker 服务失败，请手动检查"
  elif command -v rc-update >/dev/null 2>&1 && command -v rc-service >/dev/null 2>&1; then
    rc-update add docker default >/dev/null 2>&1 || true
    rc-service docker start || warn "启动 OpenRC docker 服务失败，请手动检查"
  fi

  ok "Docker 状态：$(docker --version 2>/dev/null || echo '未找到 docker 命令')"
  docker compose version 2>/dev/null || true

  if confirm_yn "是否配置 Docker 全局日志轮转（max-size=50m, max-file=3，防止日志撑爆磁盘）？" Y; then
    configure_docker_log_rotation "50m" "3" || true
  fi
}

# ==============================================================================
# 模块 11：NodeQuality 测试
# ==============================================================================
mod_nodequality() {
  require_cmds curl || return 1
  printf '\n%s=== NodeQuality 综合网络与质量测试 ===%s\n' "$C_BOLD" "$C_RESET"
  msg "即将运行：https://run.NodeQuality.com"
  confirm_yn "确认开始测试？" Y || { msg "已取消"; return 0; }
  bash <(curl -fsSL --connect-timeout 15 https://run.NodeQuality.com)
}

# ==============================================================================
# 模块 12：系统信息与状态速查（只读）
# ==============================================================================
mod_status() {
  printf '\n%s=== 系统信息与状态速查 ===%s\n' "$C_BOLD" "$C_RESET"
  local os_name virt cc qdisc
  os_name="$(detect_os_name)"
  virt="$(detect_virt_type)"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'N/A')"
  qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo 'N/A')"

  printf '主机名    : %s\n' "$(hostname)"
  printf '系统      : %s\n' "$os_name"
  printf '内核/架构 : %s (%s)\n' "$(uname -r)" "$(uname -m)"
  printf '虚拟化    : %s\n' "$virt"
  printf '运行时间  : %s\n' "$(uptime -p 2>/dev/null || uptime)"
  printf 'TCP BBR   : cc=%s | qdisc=%s\n' "$cc" "$qdisc"
  printf 'Docker    : %s\n' "$(docker --version 2>/dev/null || echo '未安装')"

  printf '\n%s[内存与 Swap]%s\n' "$C_CYAN" "$C_RESET"
  show_mem_human

  printf '\n%s[磁盘使用 (根分区)]%s\n' "$C_CYAN" "$C_RESET"
  df_root_line -h | awk '{printf "设备: %s | 总计: %s | 已用: %s (%s) | 可用: %s\n", $1, $2, $3, $5, $4}'

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    printf '\n%s[相关 systemd 服务]%s\n' "$C_CYAN" "$C_RESET"
    systemctl list-units --all 'gost-*.service' 'cf-ddns.timer' 'cloudflared.service' 'docker.service' --no-pager 2>/dev/null || true
  elif command -v rc-service >/dev/null 2>&1; then
    printf '\n%s[相关 OpenRC 服务]%s\n' "$C_CYAN" "$C_RESET"
    local svc
    for svc in sshd docker crond cloudflared; do
      [[ -x "/etc/init.d/${svc}" ]] && rc-service "$svc" status 2>/dev/null || true
    done
  fi

  if command -v curl >/dev/null 2>&1; then
    printf '\n'
    if confirm_yn "是否查询公网 IPv4 / IPv6？" N; then
      local v4 v6
      v4="$(curl -4 -fsS --connect-timeout 5 --max-time 6 https://api4.ipify.org 2>/dev/null || true)"
      v6="$(curl -6 -fsS --connect-timeout 5 --max-time 6 https://api6.ipify.org 2>/dev/null || true)"
      echo "公网 IPv4 : ${v4:-不可用}"
      echo "公网 IPv6 : ${v6:-不可用}"
    fi
  fi
}

# ==============================================================================
# 模块 13：安装/更新全局快捷命令 /usr/local/bin/ops
# ==============================================================================
mod_install_self() {
  require_root || return 1
  printf '\n%s=== 安装 / 更新快捷命令 ops ===%s\n' "$C_BOLD" "$C_RESET"

  local dst="/usr/local/bin/ops"
  local src=""
  if [[ -f "$OPS_SCRIPT_PATH" ]]; then
    src="$(cd "$(dirname "$OPS_SCRIPT_PATH")" && pwd)/$(basename "$OPS_SCRIPT_PATH")"
  fi

  install_from_github() {
    require_cmds curl mktemp install || return 1
    local tmp_script
    tmp_script="$(mktemp)"
    trap 'rm -f -- "${tmp_script:-}"' RETURN
    step "从 GitHub 拉取最新版 ops.sh..."
    curl -fsSL --connect-timeout 15 --max-time 60 "$OPS_REPO_RAW_URL" -o "$tmp_script" || {
      err "下载失败：${OPS_REPO_RAW_URL}"
      return 1
    }
    if ! bash -n "$tmp_script"; then
      err "下载的文件语法校验未通过，已中止覆盖。"
      return 1
    fi
    install -m 0755 "$tmp_script" "$dst"
    ok "已从 GitHub 安装/更新到 ${dst}（$("$dst" --version 2>/dev/null || echo 'ok')）"
  }

  if [[ -n "$src" && "$src" != "$dst" ]]; then
    echo "1) 从当前本地脚本安装到 ${dst}"
    echo "2) 从 GitHub 仓库拉取最新版安装到 ${dst}"
    echo "0) 返回"
    local mode
    read_prompt mode "请选择方式" "1" || return 1
    case "$mode" in
      1)
        install -m 0755 "$src" "$dst"
        ok "已安装到 ${dst}，之后在任意目录直接输入 ops 即可打开工具箱。"
        ;;
      2) install_from_github ;;
      0) msg "返回主菜单" ;;
      *) err "无效选择"; return 1 ;;
    esac
  else
    msg "将从 GitHub 拉取最新版并安装/更新到 ${dst}："
    echo "  ${OPS_REPO_RAW_URL}"
    confirm_yn "确认继续？" Y || { msg "已取消"; return 0; }
    install_from_github
  fi
}

is_valid_ssh_pubkey() {
  local key="$1"
  [[ "$key" =~ ^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]{20,}([[:space:]].*)?$ ]]
}

# 在 sshd drop-in 配置文件中幂等更新或追加指定指令（不破坏其他指令）
upsert_sshd_option() {
  local file="$1" key="$2" value="$3"
  local tmp_file
  tmp_file="$(mktemp)"
  if [[ -f "$file" ]]; then
    awk -v k="$key" -v v="$value" '
      BEGIN { lk = tolower(k); found = 0 }
      {
        line = $0
        if (line ~ /^[[:space:]]*#/ || line ~ /^[[:space:]]*$/) {
          print line
          next
        }
        split(line, f, /[[:space:]]+/)
        first = (f[1] == "" ? f[2] : f[1])
        if (tolower(first) == lk) {
          if (!found) {
            print k " " v
            found = 1
          }
          next
        }
        print line
      }
      END {
        if (!found) print k " " v
      }
    ' "$file" > "$tmp_file"
  else
    printf '# Managed by ops.sh\n%s %s\n' "$key" "$value" > "$tmp_file"
  fi
  cat "$tmp_file" > "$file"
  rm -f "$tmp_file"
}

# 美化解析 SSH 日志流（兼容 journalctl --output=short-iso 与 auth.log / secure）
# 用法：render_ssh_log_report <summary|accepted|failed|filter> [filter_keyword] [limit]
render_ssh_log_report() {
  local mode="${1:-summary}"
  local filter_kw="${2:-}"
  local limit="${3:-30}"

  awk \
    -v mode="$mode" \
    -v kw="$(printf '%s' "$filter_kw" | tr '[:upper:]' '[:lower:]')" \
    -v limit="$limit" \
    -v c_reset="$C_RESET" \
    -v c_bold="$C_BOLD" \
    -v c_dim="$C_DIM" \
    -v c_green="$C_GREEN" \
    -v c_red="$C_RED" \
    -v c_yellow="$C_YELLOW" \
    -v c_cyan="$C_CYAN" '
    function format_ts(line,    a, t) {
      # ISO 格式: 2026-11-24T09:40:12+0800 或 2026-11-24T09:40:12.123456+08:00
      if (match(line, /^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}/)) {
        t = substr(line, RSTART, RLENGTH)
        gsub(/T/, " ", t)
        return t
      }
      # 传统 syslog 格式: Nov 24 09:40:12
      if (match(line, /^[A-Z][a-z]{2}[[:space:]]+[0-9]{1,2}[[:space:]]+[0-9]{2}:[0-9]{2}:[0-9]{2}/)) {
        t = substr(line, RSTART, RLENGTH)
        gsub(/[[:space:]]+/, " ", t)
        return t
      }
      return "-"
    }

    function print_table_header() {
      # 按等宽终端实际显示宽度对齐（每个中文字符占 2 列）
      printf "%s时间                 状态        方式         用户名            来源 IP                 端口%s\n", \
        c_bold, c_reset
      printf "%s----------------------------------------------------------------------------------------------%s\n", c_dim, c_reset
    }

    function print_row(ts, st, method, user, ip, port,    badge) {
      if (st == "OK")        badge = c_green  "[成功]    " c_reset
      else if (st == "FAIL") badge = c_red    "[失败]    " c_reset
      else if (st == "INV")  badge = c_yellow "[非法用户]" c_reset
      else                   badge = c_dim    "[其他]    " c_reset
      printf "%-19s  %s  %-11s  %-16s  %-22s  %s\n", ts, badge, method, user, ip, port
    }

    function print_bar(val, maxv,    w, n, i, bar) {
      w = 20
      n = (maxv > 0 ? int((val * w + maxv - 1) / maxv) : 0)
      if (n < 1 && val > 0) n = 1
      bar = ""
      for (i = 0; i < n; i++) bar = bar "#"
      return bar
    }

    {
      line = $0
      st = ""; method = "-"; user = "-"; ip = "-"; port = "-"

      # 1) Accepted <method> for <user> from <ip> port <port>
      if (line ~ /Accepted [^ ]+ for [^ ]+ from [^ ]+ port [0-9]+/) {
        st = "OK"
        sub(/^.*Accepted /, "", line)
        split(line, f, /[[:space:]]+/)
        method = f[1]; user = f[3]; ip = f[5]; port = f[7]
      }
      # 2) Failed <method> for invalid user <user> from <ip> port <port>
      else if (line ~ /Failed [^ ]+ for invalid user [^ ]+ from [^ ]+ port [0-9]+/) {
        st = "INV"
        sub(/^.*Failed /, "", line)
        split(line, f, /[[:space:]]+/)
        method = f[1]; user = f[5]; ip = f[7]; port = f[9]
      }
      # 3) Failed <method> for <user> from <ip> port <port>
      else if (line ~ /Failed [^ ]+ for [^ ]+ from [^ ]+ port [0-9]+/) {
        st = "FAIL"
        sub(/^.*Failed /, "", line)
        split(line, f, /[[:space:]]+/)
        method = f[1]; user = f[3]; ip = f[5]; port = f[7]
      }
      # 4) Invalid user <user> from <ip> [port <port>]
      else if (line ~ /Invalid user [^ ]+ from [^ ]+/) {
        st = "INV"
        sub(/^.*Invalid user /, "", line)
        split(line, f, /[[:space:]]+/)
        method = "invalid"; user = f[1]; ip = f[3]
        if (f[4] == "port" && f[5] != "") port = f[5]
      }
      else {
        next
      }

      ts = format_ts($0)

      if (mode == "filter") {
        hay = tolower(ts " " st " " method " " user " " ip " " port)
        if (kw != "" && index(hay, kw) == 0) next
      }

      total++
      ev_ts[total] = ts
      ev_st[total] = st
      ev_m[total]  = method
      ev_u[total]  = user
      ev_ip[total] = ip
      ev_p[total]  = port

      if (st == "OK") {
        ok_cnt++
        ok_idx[ok_cnt] = total
      } else {
        if (st == "FAIL") fail_cnt++
        if (st == "INV")  inv_cnt++
        bad_cnt++
        bad_idx[bad_cnt] = total
        if (ip != "-") fail_ip[ip]++
        if (user != "-") fail_user[user]++
      }
    }

    END {
      if (total == 0) {
        printf "%s未匹配到相关 SSH 登录事件。%s\n", c_yellow, c_reset
        exit 0
      }

      if (mode == "accepted") {
        if (ok_cnt == 0) {
          printf "%s暂无成功登录记录。%s\n", c_yellow, c_reset
          exit 0
        }
        start = ok_cnt - limit + 1
        if (start < 1) start = 1
        print_table_header()
        for (i = ok_cnt; i >= start; i--) {
          idx = ok_idx[i]
          print_row(ev_ts[idx], ev_st[idx], ev_m[idx], ev_u[idx], ev_ip[idx], ev_p[idx])
        }
        printf "\n%s共 %d 条成功记录（已显示最近 %d 条）%s\n", c_dim, ok_cnt, ok_cnt - start + 1, c_reset
        exit 0
      }

      if (mode == "failed") {
        if (bad_cnt == 0) {
          printf "%s暂无失败或非法用户尝试记录。%s\n", c_green, c_reset
          exit 0
        }
        start = bad_cnt - limit + 1
        if (start < 1) start = 1
        print_table_header()
        for (i = bad_cnt; i >= start; i--) {
          idx = bad_idx[i]
          print_row(ev_ts[idx], ev_st[idx], ev_m[idx], ev_u[idx], ev_ip[idx], ev_p[idx])
        }
        printf "\n%s共 %d 条异常记录（失败 %d / 非法用户 %d，已显示最近 %d 条）%s\n", \
          c_dim, bad_cnt, fail_cnt + 0, inv_cnt + 0, bad_cnt - start + 1, c_reset
        exit 0
      }

      if (mode == "filter") {
        start = total - limit + 1
        if (start < 1) start = 1
        print_table_header()
        for (i = total; i >= start; i--) {
          print_row(ev_ts[i], ev_st[i], ev_m[i], ev_u[i], ev_ip[i], ev_p[i])
        }
        printf "\n%s共匹配 %d 条记录（已显示最近 %d 条）%s\n", c_dim, total, total - start + 1, c_reset
        exit 0
      }

      # summary 模式：统计卡片 + 最近成功登录 + Top 攻击 IP + Top 被爆破用户名
      uniq_bad_ip = 0
      for (k in fail_ip) uniq_bad_ip++

      printf "%s[统计总览]%s\n", c_cyan, c_reset
      printf "  成功登录: %s%d%s   |   认证失败: %s%d%s   |   非法用户: %s%d%s   |   异常来源 IP 数: %s%d%s\n", \
        c_green, ok_cnt + 0, c_reset, \
        c_red, fail_cnt + 0, c_reset, \
        c_yellow, inv_cnt + 0, c_reset, \
        c_bold, uniq_bad_ip, c_reset

      printf "\n%s[最近成功登录（最多 10 条）]%s\n", c_cyan, c_reset
      if (ok_cnt == 0) {
        printf "  %s（无）%s\n", c_dim, c_reset
      } else {
        start = ok_cnt - 9
        if (start < 1) start = 1
        print_table_header()
        for (i = ok_cnt; i >= start; i--) {
          idx = ok_idx[i]
          print_row(ev_ts[idx], ev_st[idx], ev_m[idx], ev_u[idx], ev_ip[idx], ev_p[idx])
        }
      }

      printf "\n%s[异常来源 IP Top 10]%s\n", c_cyan, c_reset
      if (uniq_bad_ip == 0) {
        printf "  %s（无异常记录）%s\n", c_green, c_reset
      } else {
        max_ip = 0
        for (k in fail_ip) if (fail_ip[k] > max_ip) max_ip = fail_ip[k]
        for (rank = 1; rank <= 10; rank++) {
          best_k = ""; best_v = 0
          for (k in fail_ip) {
            if (!(k in used_ip) && fail_ip[k] > best_v) {
              best_v = fail_ip[k]; best_k = k
            }
          }
          if (best_k == "") break
          used_ip[best_k] = 1
          printf "  %2d. %-24s %6d 次  %s%s%s\n", \
            rank, best_k, best_v, c_red, print_bar(best_v, max_ip), c_reset
        }
      }

      uniq_u = 0
      for (k in fail_user) uniq_u++
      printf "\n%s[被尝试用户名 Top 10]%s\n", c_cyan, c_reset
      if (uniq_u == 0) {
        printf "  %s（无异常记录）%s\n", c_green, c_reset
      } else {
        for (rank = 1; rank <= 10; rank++) {
          best_k = ""; best_v = 0
          for (k in fail_user) {
            if (!(k in used_u) && fail_user[k] > best_v) {
              best_v = fail_user[k]; best_k = k
            }
          }
          if (best_k == "") break
          used_u[best_k] = 1
          printf "  %2d. %-20s %6d 次\n", rank, best_k, best_v
        }
      }
    }
  '
}

# ==============================================================================
# 模块 14：SSH 安全配置（改端口 / 改密码 / 密钥登录 / 防锁死保护）
# ==============================================================================
mod_ssh_config() {
  require_root || return 1
  require_cmds sshd || return 1

  local SSHD_MAIN="/etc/ssh/sshd_config"
  local SSHD_DROP_DIR="/etc/ssh/sshd_config.d"
  local SSHD_DROP_FILE="${SSHD_DROP_DIR}/01-ops-ssh.conf"
  local SOCKET_DROP_DIR="/etc/systemd/system/ssh.socket.d"
  local SOCKET_DROP_FILE="${SOCKET_DROP_DIR}/override.conf"
  local BACKUP_ROOT="/var/backups/ops-ssh"

  detect_ssh_service() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      if systemctl list-unit-files ssh.service --no-legend 2>/dev/null | grep -q '^ssh\.service'; then
        echo "ssh"
        return 0
      elif systemctl list-unit-files sshd.service --no-legend 2>/dev/null | grep -q '^sshd\.service'; then
        echo "sshd"
        return 0
      fi
    fi
    if [[ -x /etc/init.d/ssh ]]; then
      echo "ssh"
    else
      echo "sshd"
    fi
  }

  ssh_socket_active() {
    command -v systemctl >/dev/null 2>&1 \
      && [[ -d /run/systemd/system ]] \
      && (systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null)
  }

  get_user_home() {
    local u="$1"
    if command -v getent >/dev/null 2>&1; then
      getent passwd "$u" | cut -d: -f6
    else
      awk -F: -v user="$u" '$1==user{print $6; exit}' /etc/passwd
    fi
  }

  count_valid_keys() {
    local ak_file="$1" cnt=0 line
    [[ -f "$ak_file" ]] || { echo 0; return; }
    while IFS= read -r line; do
      is_valid_ssh_pubkey "$line" && cnt=$((cnt + 1))
    done < "$ak_file"
    echo "$cnt"
  }

  ssh_backup() {
    local bk="${BACKUP_ROOT}/ssh-$(date +%Y%m%d-%H%M%S)-$$"
    install -d -m 0700 "$bk"
    [[ ! -f "$SSHD_MAIN" ]] || cp -a "$SSHD_MAIN" "${bk}/sshd_config"
    [[ ! -f "$SSHD_DROP_FILE" ]] || cp -a "$SSHD_DROP_FILE" "${bk}/01-ops-ssh.conf"
    [[ ! -f "$SOCKET_DROP_FILE" ]] || cp -a "$SOCKET_DROP_FILE" "${bk}/ssh.socket.override.conf"
    echo "$bk"
  }

  ssh_restore() {
    local bk="$1" svc
    svc="$(detect_ssh_service)"
    [[ -f "${bk}/sshd_config" ]] && cp -a "${bk}/sshd_config" "$SSHD_MAIN"
    if [[ -f "${bk}/01-ops-ssh.conf" ]]; then
      mkdir -p "$SSHD_DROP_DIR"
      cp -a "${bk}/01-ops-ssh.conf" "$SSHD_DROP_FILE"
    else
      rm -f "$SSHD_DROP_FILE"
    fi
    if [[ -f "${bk}/ssh.socket.override.conf" ]]; then
      mkdir -p "$SOCKET_DROP_DIR"
      cp -a "${bk}/ssh.socket.override.conf" "$SOCKET_DROP_FILE"
    else
      rm -f "$SOCKET_DROP_FILE"
    fi
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      systemctl daemon-reload
      if ssh_socket_active; then
        systemctl restart ssh.socket || true
      fi
      systemctl reload-or-restart "$svc" || true
    elif command -v service >/dev/null 2>&1; then
      service "$svc" restart || true
    fi
  }

  ensure_dropin_included() {
    mkdir -p "$SSHD_DROP_DIR"
    # 确保 sshd_config 顶部包含 Include /etc/ssh/sshd_config.d/*.conf（OpenSSH 首个匹配生效）
    if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_MAIN" 2>/dev/null; then
      local tmp_main
      tmp_main="$(mktemp)"
      printf 'Include /etc/ssh/sshd_config.d/*.conf\n\n' > "$tmp_main"
      cat "$SSHD_MAIN" >> "$tmp_main"
      cat "$tmp_main" > "$SSHD_MAIN"
      rm -f "$tmp_main"
    fi
  }

  validate_and_reload_ssh() {
    local bk="$1" new_port="${2:-}" svc
    svc="$(detect_ssh_service)"

    if ! sshd -t; then
      err "sshd -t 配置校验失败！正在自动回滚到备份：${bk}"
      ssh_restore "$bk"
      return 1
    fi

    if [[ -n "$new_port" ]] && ssh_socket_active; then
      step "检测到 systemd ssh.socket 激活模式（如 Ubuntu 22.10+/24.04），同步写入 socket 监听端口 ${new_port}..."
      mkdir -p "$SOCKET_DROP_DIR"
      cat > "$SOCKET_DROP_FILE" <<EOF
[Socket]
ListenStream=
ListenStream=${new_port}
EOF
      systemctl daemon-reload
      if ! systemctl restart ssh.socket; then
        err "重启 ssh.socket 失败，正在自动回滚..."
        ssh_restore "$bk"
        return 1
      fi
    fi

    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      if ! systemctl reload-or-restart "$svc"; then
        err "重载 ${svc} 失败，正在自动回滚..."
        ssh_restore "$bk"
        return 1
      fi
    elif command -v service >/dev/null 2>&1; then
      service "$svc" restart || { err "重启 ${svc} 失败，正在回滚..."; ssh_restore "$bk"; return 1; }
    elif command -v rc-service >/dev/null 2>&1; then
      rc-service "$svc" restart || { err "重启 ${svc} 失败，正在回滚..."; ssh_restore "$bk"; return 1; }
    fi
    ok "SSH 配置校验通过并已重载服务（备份：${bk}）"
  }

  show_ssh_summary() {
    local eff ports pass_auth pub_auth root_login
    eff="$(sshd -T 2>/dev/null || true)"
    ports="$(awk '/^port /{p = p (p ? "," : "") $2} END{print (p ? p : "-")}' <<< "$eff")"
    pass_auth="$(awk '/^passwordauthentication /{print $2; exit}' <<< "$eff")"
    pub_auth="$(awk '/^pubkeyauthentication /{print $2; exit}' <<< "$eff")"
    root_login="$(awk '/^permitrootlogin /{print $2; exit}' <<< "$eff")"
    local sock_note=""
    ssh_socket_active && sock_note=" | socket激活:是"
    printf '%s当前生效 SSH：端口 %s | 密码登录 %s | 密钥登录 %s | Root登录 %s%s%s\n' \
      "$C_DIM" "${ports:--}" "${pass_auth:--}" "${pub_auth:--}" "${root_login:--}" "$sock_note" "$C_RESET"
  }

  printf '\n%s=== SSH 安全配置 ===%s\n' "$C_BOLD" "$C_RESET"
  show_ssh_summary
  printf '\n'
  echo "1) 修改 SSH 端口（兼容 Ubuntu ssh.socket + 防火墙/SELinux 处理）"
  echo "2) 修改用户密码（passwd）"
  echo "3) 配置 SSH 公钥登录与认证策略（添加公钥 / 开关密码与 Root 登录）"
  echo "4) 查看当前生效 SSH 关键配置与监听端口"
  echo "5) 从备份目录恢复 SSH 配置"
  echo "0) 返回"

  local op
  read_prompt op "请选择操作" "1" || return 1

  case "$op" in
    1)
      local new_port
      read_prompt new_port "请输入新的 SSH 端口（建议 10000-65535）" "" || return 1
      if [[ ! "$new_port" =~ ^[0-9]{1,5}$ ]] || (( 10#$new_port < 1 || 10#$new_port > 65535 )); then
        err "端口不合法（必须是 1-65535 整数）。"
        return 1
      fi
      new_port=$((10#$new_port))

      if command -v ss >/dev/null 2>&1; then
        if ss -H -lntp 2>/dev/null | grep -Ev 'sshd|systemd' | awk '{print $4}' | grep -Eq ":${new_port}$"; then
          err "端口 ${new_port} 已被其他非 SSH 进程占用！"
          return 1
        fi
      elif command -v netstat >/dev/null 2>&1; then
        if netstat -lntp 2>/dev/null | grep -Ev 'sshd|systemd' | awk '{print $4}' | grep -Eq ":${new_port}$"; then
          err "端口 ${new_port} 已被其他非 SSH 进程占用！"
          return 1
        fi
      fi

      confirm_yn "确认将 SSH 端口修改为 ${new_port}？" N || { msg "已取消"; return 0; }

      # SELinux 端口上下文放行
      if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null || true)" == "Enforcing" ]]; then
        if command -v semanage >/dev/null 2>&1; then
          step "SELinux Enforcing 模式：放行端口 ${new_port} 到 ssh_port_t..."
          semanage port -a -t ssh_port_t -p tcp "$new_port" 2>/dev/null \
            || semanage port -m -t ssh_port_t -p tcp "$new_port" 2>/dev/null \
            || warn "semanage 放行失败，请手动检查 SELinux 端口策略"
        else
          warn "检测到 SELinux Enforcing 且未安装 semanage，新端口可能被拦截！"
        fi
      fi

      # 防火墙提前放行新端口
      if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi 'Status: active'; then
        if confirm_yn "检测到 UFW 防火墙已开启，是否立即放行 ${new_port}/tcp？" Y; then
          ufw allow "${new_port}/tcp" || warn "ufw allow 失败"
        fi
      elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        if confirm_yn "检测到 firewalld 已开启，是否立即放行 ${new_port}/tcp？" Y; then
          firewall-cmd --permanent --add-port="${new_port}/tcp" && firewall-cmd --reload || warn "firewall-cmd 放行失败"
        fi
      fi

      local bk
      bk="$(ssh_backup)"
      ensure_dropin_included
      upsert_sshd_option "$SSHD_DROP_FILE" "Port" "$new_port"
      chmod 600 "$SSHD_DROP_FILE"

      validate_and_reload_ssh "$bk" "$new_port" || return 1
      printf '\n'
      warn "请勿关闭当前 SSH 窗口！请立即新开终端测试：ssh -p ${new_port} <user>@<VPS_IP>"
      warn "确认新端口能正常登录后，再退出当前会话（云厂商安全组也需放行 TCP ${new_port}）。"
      ;;

    2)
      local def_user="${SUDO_USER:-root}" target_user
      read_prompt target_user "请输入要修改密码的用户名" "$def_user" || return 1
      if ! id -u "$target_user" >/dev/null 2>&1; then
        err "用户不存在：${target_user}"
        return 1
      fi
      msg "即将为用户 ${target_user} 设置新密码（由系统 passwd 交互完成）："
      if [[ -r /dev/tty ]]; then
        passwd "$target_user" </dev/tty
      else
        passwd "$target_user"
      fi
      ;;

    3)
      local def_user="${SUDO_USER:-root}" target_user target_home ssh_dir ak_file
      read_prompt target_user "要配置公钥的目标用户名" "$def_user" || return 1
      if ! id -u "$target_user" >/dev/null 2>&1; then
        err "用户不存在：${target_user}"
        return 1
      fi
      target_home="$(get_user_home "$target_user")"
      [[ -n "$target_home" && -d "$target_home" ]] || { err "找不到用户主目录：${target_user}"; return 1; }
      ssh_dir="${target_home}/.ssh"
      ak_file="${ssh_dir}/authorized_keys"

      local key_cnt
      key_cnt="$(count_valid_keys "$ak_file")"
      echo "用户 ${target_user} 当前有效公钥数：${key_cnt} (${ak_file})"
      echo "1) 粘贴添加 SSH 公钥"
      echo "2) 从 GitHub 拉取公钥 (https://github.com/<username>.keys)"
      echo "3) 查看/删除已有公钥"
      echo "4) 配置认证策略（启用密钥 / 开关密码登录 / 设置 PermitRootLogin）"
      echo "0) 返回"
      local kop
      read_prompt kop "请选择操作" "1" || return 1

      append_key_dedup() {
        local pubkey="$1"
        if ! is_valid_ssh_pubkey "$pubkey"; then
          warn "跳过非法公钥格式：${pubkey:0:40}..."
          return 1
        fi
        mkdir -p "$ssh_dir"
        chmod 700 "$ssh_dir"
        touch "$ak_file"
        chmod 600 "$ak_file"
        if grep -Fqx "$pubkey" "$ak_file"; then
          msg "公钥已存在，跳过重复写入。"
        else
          printf '%s\n' "$pubkey" >> "$ak_file"
          ok "已添加公钥：${pubkey:0:48}..."
        fi
        chown -R "${target_user}:$(id -gn "$target_user")" "$ssh_dir"
      }

      case "$kop" in
        1)
          local pubkey
          read_prompt pubkey "请粘贴完整 SSH 公钥（如 ssh-ed25519 AAAA...）" "" || return 1
          append_key_dedup "$pubkey" || return 1
          ;;
        2)
          require_cmds curl || return 1
          local gh_user gh_keys line added=0
          read_prompt gh_user "请输入 GitHub 用户名（如 realLeoKnox）" "" || return 1
          [[ "$gh_user" =~ ^[A-Za-z0-9-]+$ ]] || { err "GitHub 用户名不合法"; return 1; }
          step "拉取 https://github.com/${gh_user}.keys ..."
          gh_keys="$(curl -fsSL --connect-timeout 15 --max-time 20 "https://github.com/${gh_user}.keys" || true)"
          if [[ -z "$gh_keys" ]]; then
            err "未获取到任何公钥（用户不存在或未配置公开 SSH Key）。"
            return 1
          fi
          echo "获取到以下公钥："
          printf '%s\n' "$gh_keys" | awk '{printf "  %d) %s %s...\n", NR, $1, substr($2, 1, 24)}'
          confirm_yn "确认将这些公钥写入 ${ak_file}？" Y || { msg "已取消"; return 0; }
          while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            if append_key_dedup "$line"; then
              added=$((added + 1))
            fi
          done <<< "$gh_keys"
          ok "共处理 ${added} 条公钥。"
          ;;
        3)
          if [[ ! -s "$ak_file" ]]; then
            warn "${ak_file} 为空或不存在。"
            return 0
          fi
          awk '{printf "  %2d) %s %s... %s\n", NR, $1, substr($2,1,20), ($3 ? $3 : "")}' "$ak_file"
          local del_ln
          read_prompt del_ln "输入要删除的行号（留空返回）" "" || return 1
          if [[ -n "$del_ln" ]]; then
            if [[ ! "$del_ln" =~ ^[0-9]+$ ]]; then
              err "行号必须是数字"
              return 1
            fi
            confirm_yn "确认删除第 ${del_ln} 行公钥？" N || { msg "已取消"; return 0; }
            local tmp_ak
            tmp_ak="$(mktemp)"
            awk -v n="$del_ln" 'NR != n' "$ak_file" > "$tmp_ak"
            cat "$tmp_ak" > "$ak_file"
            rm -f "$tmp_ak"
            chmod 600 "$ak_file"
            chown "${target_user}:$(id -gn "$target_user")" "$ak_file"
            ok "已删除第 ${del_ln} 行。"
          fi
          return 0
          ;;
        4) ;;
        0) return 0 ;;
        *) err "无效选择"; return 1 ;;
      esac

      # 若刚添加完公钥，询问是否继续调整认证策略；若选 4 直接进入策略设置
      if [[ "$kop" == "1" || "$kop" == "2" ]]; then
        confirm_yn "是否继续调整 SSH 认证策略（如关闭密码登录 / 限制 Root 仅密钥登录）？" Y || return 0
      fi

      key_cnt="$(count_valid_keys "$ak_file")"
      local root_key_cnt
      root_key_cnt="$(count_valid_keys /root/.ssh/authorized_keys)"

      local disable_pass="N" root_mode=""
      if (( key_cnt == 0 && root_key_cnt == 0 )); then
        warn "检测到 ${target_user} 与 root 均无有效公钥，为防止锁死，本次禁止关闭密码登录！"
      else
        if confirm_yn "是否禁用 SSH 密码登录（仅允许密钥登录，推荐）？" N; then
          disable_pass="Y"
        fi
      fi

      echo
      echo "设置 PermitRootLogin："
      echo "  1) prohibit-password（仅允许密钥登录 root，推荐）"
      echo "  2) yes（允许 root 密码/密钥登录）"
      echo "  3) no（完全禁止 root SSH 登录）"
      echo "  4) 保持现状不修改"
      local rchoice
      read_prompt rchoice "选择 [1-4]" "1" || return 1
      case "$rchoice" in
        1) root_mode="prohibit-password" ;;
        2) root_mode="yes" ;;
        3)
          if [[ "$target_user" == "root" ]]; then
            warn "当前目标用户是 root，禁止 root 登录前请确保已有其他具备 sudo 权限的普通用户！"
            confirm_yn "仍确认设置 PermitRootLogin no？" N || { msg "已取消"; return 0; }
          fi
          root_mode="no"
          ;;
        4) root_mode="" ;;
        *) err "无效选择"; return 1 ;;
      esac

      local bk
      bk="$(ssh_backup)"
      ensure_dropin_included
      upsert_sshd_option "$SSHD_DROP_FILE" "PubkeyAuthentication" "yes"
      if [[ "$disable_pass" == "Y" ]]; then
        upsert_sshd_option "$SSHD_DROP_FILE" "PasswordAuthentication" "no"
        if sshd -T 2>/dev/null | grep -q '^kbdinteractiveauthentication '; then
          upsert_sshd_option "$SSHD_DROP_FILE" "KbdInteractiveAuthentication" "no"
        else
          upsert_sshd_option "$SSHD_DROP_FILE" "ChallengeResponseAuthentication" "no"
        fi
      else
        if confirm_yn "是否显式开启密码登录（PasswordAuthentication yes）？选 N 保持现状" N; then
          upsert_sshd_option "$SSHD_DROP_FILE" "PasswordAuthentication" "yes"
        fi
      fi
      if [[ -n "$root_mode" ]]; then
        upsert_sshd_option "$SSHD_DROP_FILE" "PermitRootLogin" "$root_mode"
      fi
      chmod 600 "$SSHD_DROP_FILE"

      validate_and_reload_ssh "$bk" || return 1
      show_ssh_summary
      warn "请勿关闭当前 SSH 会话！请新开终端测试公钥登录成功后再退出。"
      ;;

    4)
      printf '\n%s[sshd -T 关键生效配置]%s\n' "$C_CYAN" "$C_RESET"
      sshd -T 2>/dev/null | grep -E '^(port|listenaddress|permitrootlogin|pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|maxauthtries|allowusers|allowgroups) ' || true
      printf '\n%s[SSH 监听端口]%s\n' "$C_CYAN" "$C_RESET"
      if command -v ss >/dev/null 2>&1; then
        ss -H -lntp 2>/dev/null | grep -E 'sshd|systemd' || true
      elif command -v netstat >/dev/null 2>&1; then
        netstat -lntp 2>/dev/null | grep -E 'sshd|systemd' || true
      fi
      if [[ -f "$SSHD_DROP_FILE" ]]; then
        printf '\n%s[%s]%s\n' "$C_CYAN" "$SSHD_DROP_FILE" "$C_RESET"
        cat "$SSHD_DROP_FILE"
      fi
      ;;

    5)
      msg "可用 SSH 备份："
      find "$BACKUP_ROOT" -maxdepth 1 -type d -name 'ssh-*' -print 2>/dev/null | sort || true
      local target_bk
      read_prompt target_bk "请输入完整备份目录绝对路径" "" || return 1
      [[ "$target_bk" == "${BACKUP_ROOT}/ssh-"* && -d "$target_bk" && -f "${target_bk}/sshd_config" ]] \
        || { err "备份路径不合法"; return 1; }
      confirm_yn "确认恢复该备份并重载 SSH 服务？" N || { msg "已取消"; return 0; }
      ssh_restore "$target_bk"
      ok "已从备份恢复 SSH 配置。"
      show_ssh_summary
      ;;

    0) msg "返回主菜单" ;;
    *) err "无效选择"; return 1 ;;
  esac
}

# ==============================================================================
# 模块 15：查询 SSH 日志（美化输出 + 爆破统计 + 实时跟踪）
# ==============================================================================
mod_ssh_logs() {
  printf '\n%s=== SSH 日志审计与美化查询 ===%s\n' "$C_BOLD" "$C_RESET"

  local LOG_SOURCE="" LOG_FILE="" JOURNAL_ARGS=()

  detect_ssh_log_source() {
    if command -v journalctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      if journalctl -u ssh -u sshd -n 1 --no-pager >/dev/null 2>&1 \
        && [[ -n "$(journalctl -u ssh -u sshd -n 1 --no-pager --output=short-iso 2>/dev/null | grep -v '^-- ' || true)" ]]; then
        LOG_SOURCE="journald"
        JOURNAL_ARGS=(-u ssh -u sshd --no-pager --output=short-iso)
        return 0
      elif journalctl _COMM=sshd -n 1 --no-pager >/dev/null 2>&1 \
        && [[ -n "$(journalctl _COMM=sshd -n 1 --no-pager --output=short-iso 2>/dev/null | grep -v '^-- ' || true)" ]]; then
        LOG_SOURCE="journald"
        JOURNAL_ARGS=(_COMM=sshd --no-pager --output=short-iso)
        return 0
      fi
    fi
    if [[ -r /var/log/auth.log ]]; then
      LOG_SOURCE="file"
      LOG_FILE="/var/log/auth.log"
      return 0
    elif [[ -r /var/log/secure ]]; then
      LOG_SOURCE="file"
      LOG_FILE="/var/log/secure"
      return 0
    elif [[ -r /var/log/messages ]]; then
      LOG_SOURCE="file"
      LOG_FILE="/var/log/messages"
      return 0
    fi
    return 1
  }

  if ! detect_ssh_log_source; then
    err "无法读取 SSH 日志（需要 root/adm 权限，或系统尚未产生 sshd / auth.log / secure / messages 日志）。"
    return 1
  fi

  stream_ssh_logs() {
    local since_opt="${1:-}"
    if [[ "$LOG_SOURCE" == "journald" ]]; then
      if [[ -n "$since_opt" ]]; then
        journalctl "${JOURNAL_ARGS[@]}" --since "$since_opt" 2>/dev/null || true
      else
        journalctl "${JOURNAL_ARGS[@]}" -n 5000 2>/dev/null || true
      fi
    else
      grep -E 'sshd(\[[0-9]+\])?:' "$LOG_FILE" 2>/dev/null || true
    fi
  }

  if [[ "$LOG_SOURCE" == "journald" ]]; then
    echo "数据源：systemd journal (${JOURNAL_ARGS[0]} ${JOURNAL_ARGS[1]})"
  else
    echo "数据源：${LOG_FILE}"
  fi
  printf '\n'
  echo "1) 综合安全概览（统计卡片 + 最近成功登录 + 异常 IP/用户名 Top 10 + 在线会话）"
  echo "2) 查看最近成功登录记录"
  echo "3) 查看最近失败 / 爆破尝试记录"
  echo "4) 按指定 IP 或用户名筛选"
  echo "5) 实时跟踪 SSH 日志（彩色高亮，Ctrl+C 返回）"
  echo "0) 返回"

  local op
  read_prompt op "请选择查询方式" "1" || return 1

  case "$op" in
    1)
      local since=""
      if [[ "$LOG_SOURCE" == "journald" ]]; then
        echo "时间范围：1) 最近 24 小时  2) 最近 7 天  3) 最近 30 天  4) 全部(最多 5000 行)"
        local rng
        read_prompt rng "选择 [1-4]" "2" || return 1
        case "$rng" in
          1) since="24 hours ago" ;;
          2) since="7 days ago" ;;
          3) since="30 days ago" ;;
          4) since="" ;;
          *) err "无效选择"; return 1 ;;
        esac
      fi
      printf '\n'
      stream_ssh_logs "$since" | render_ssh_log_report summary
      printf '\n%s[当前在线会话 (who)]%s\n' "$C_CYAN" "$C_RESET"
      who 2>/dev/null || echo "（无）"
      ;;

    2)
      local n
      read_prompt n "显示最近多少条成功记录" "30" || return 1
      [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) || { err "请输入正整数"; return 1; }
      printf '\n'
      stream_ssh_logs "" | render_ssh_log_report accepted "" "$n"
      ;;

    3)
      local n
      read_prompt n "显示最近多少条失败/非法尝试记录" "40" || return 1
      [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) || { err "请输入正整数"; return 1; }
      printf '\n'
      stream_ssh_logs "" | render_ssh_log_report failed "" "$n"
      ;;

    4)
      local kw n
      read_prompt kw "请输入要筛选的 IP 或用户名关键字" "" || return 1
      [[ -n "$kw" ]] || { err "关键字不能为空"; return 1; }
      read_prompt n "最多显示多少条" "50" || return 1
      [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) || { err "请输入正整数"; return 1; }
      printf '\n'
      stream_ssh_logs "" | render_ssh_log_report filter "$kw" "$n"
      ;;

    5)
      msg "开始实时跟踪 SSH 日志（按 Ctrl+C 返回）..."
      local follow_rc=0
      (
        trap 'exit 0' INT
        if [[ "$LOG_SOURCE" == "journald" ]]; then
          journalctl "${JOURNAL_ARGS[@]}" -n 20 -f
        else
          # 兼容 BusyBox tail/grep（不支持 -F 或 --line-buffered）
          local tail_flag="-f"
          tail --help 2>&1 | grep -q -- '-F' && tail_flag="-F"
          if grep --help 2>&1 | grep -q -- '--line-buffered'; then
            tail -n 20 "$tail_flag" "$LOG_FILE" | grep --line-buffered -E 'sshd(\[[0-9]+\])?:'
          else
            tail -n 20 "$tail_flag" "$LOG_FILE" | awk '/sshd(\[[0-9]+\])?:/ { print; fflush() }'
          fi
        fi
      ) | awk -v g="$C_GREEN" -v r="$C_RED" -v y="$C_YELLOW" -v n="$C_RESET" '
        /Accepted /        { print g $0 n; fflush(); next }
        /Failed /          { print r $0 n; fflush(); next }
        /Invalid user /    { print y $0 n; fflush(); next }
        { print; fflush() }
      ' || follow_rc=$?
      return 0
      ;;

    0) msg "返回主菜单" ;;
    *) err "无效选择"; return 1 ;;
  esac
}

# 从用户输入中提取 Cloudflare Tunnel Token（支持直接粘贴 Token 或整条 cloudflared 安装/运行命令）
extract_cf_tunnel_token() {
  local raw="$1"
  # 去掉换行与首尾空白
  raw="$(printf '%s' "$raw" | tr '\r\n' '  ' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  [[ -n "$raw" ]] || return 1

  local candidate=""
  if [[ "$raw" =~ --token[[:space:]=]+[\'\"]?([A-Za-z0-9_=-]{32,})[\'\"]? ]]; then
    candidate="${BASH_REMATCH[1]}"
  elif [[ "$raw" =~ service[[:space:]]+install[[:space:]]+[\'\"]?([A-Za-z0-9_=-]{32,})[\'\"]? ]]; then
    candidate="${BASH_REMATCH[1]}"
  else
    candidate="${raw#\'}"
    candidate="${candidate%\'}"
    candidate="${candidate#\"}"
    candidate="${candidate%\"}"
  fi

  if [[ "$candidate" =~ ^[A-Za-z0-9_=-]{32,}$ ]]; then
    printf '%s' "$candidate"
    return 0
  fi
  return 1
}

# 生成默认隧道名（基于当前短主机名，规范化为合法隧道名）
default_cf_tunnel_name() {
  local h
  h="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"
  h="$(printf '%s' "$h" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//')"
  if [[ -z "$h" || "$h" == "localhost" ]]; then
    printf 'vps-tunnel'
  else
    printf '%s' "$h"
  fi
}

# 兼容解析 POST /cfd_tunnel（.result.token）与 GET /cfd_tunnel/{id}/token（.result 字符串）
parse_cf_tunnel_token_json() {
  jq -r 'if .success == true then (if (.result | type) == "string" then .result else (.result.token // empty) end) else empty end'
}

# ==============================================================================
# 模块 16：Cloudflare Tunnel（cloudflared）安装与管理（支持 systemd / OpenRC）
# ==============================================================================
mod_cf_tunnel() {
  local BIN_PATH="/usr/local/bin/cloudflared"
  local CONF_DIR="/etc/cloudflared"
  local ENV_FILE="${CONF_DIR}/token.env"
  local UNIT_FILE="/etc/systemd/system/cloudflared.service"
  local OPENRC_FILE="/etc/init.d/cloudflared"
  local OPENRC_LOG="/var/log/cloudflared.log"

  cf_has_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
  }

  cf_has_openrc() {
    command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1
  }

  cf_detect_bin() {
    if [[ -x "$BIN_PATH" ]]; then
      echo "$BIN_PATH"
    elif command -v cloudflared >/dev/null 2>&1; then
      command -v cloudflared
    else
      return 1
    fi
  }

  cf_install_binary() {
    local force="${1:-0}"
    local existing=""
    if existing="$(cf_detect_bin)" && (( force == 0 )); then
      ok "已检测到 cloudflared: $("$existing" --version 2>/dev/null | head -n 1 || echo "$existing")"
      BIN_PATH="$existing"
      return 0
    fi

    require_root || return 1
    require_cmds curl install mktemp || return 1

    local arch_tag
    case "$(uname -m)" in
      x86_64|amd64)  arch_tag="amd64" ;;
      aarch64|arm64) arch_tag="arm64" ;;
      armv7l|armv6l) arch_tag="arm" ;;
      i386|i686)     arch_tag="386" ;;
      *) err "暂不支持的 CPU 架构: $(uname -m)"; return 1 ;;
    esac

    local url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${arch_tag}"
    local tmp_bin
    tmp_bin="$(mktemp)"
    trap 'rm -f -- "${tmp_bin:-}"' RETURN

    step "下载 cloudflared-linux-${arch_tag}..."
    if ! curl -fLsS --retry 3 --connect-timeout 15 --max-time 120 "$url" -o "$tmp_bin"; then
      err "下载 cloudflared 失败：${url}"
      return 1
    fi
    chmod 0755 "$tmp_bin"

    if ! "$tmp_bin" --version >/dev/null 2>&1; then
      err "下载的 cloudflared 二进制无法在当前系统执行，已中止安装。"
      return 1
    fi

    local was_running=0
    if cf_has_systemd && systemctl is-active --quiet cloudflared 2>/dev/null; then
      was_running=1
      systemctl stop cloudflared || true
    elif cf_has_openrc && [[ -x "$OPENRC_FILE" ]] && rc-service cloudflared status >/dev/null 2>&1; then
      was_running=1
      rc-service cloudflared stop || true
    fi

    install -m 0755 "$tmp_bin" /usr/local/bin/cloudflared
    BIN_PATH="/usr/local/bin/cloudflared"
    ok "cloudflared 已安装：$("$BIN_PATH" --version 2>/dev/null | head -n 1)"

    if (( was_running == 1 )); then
      step "恢复运行 cloudflared 服务..."
      if cf_has_systemd; then
        systemctl start cloudflared || warn "重启 cloudflared 失败，请手动检查"
      elif cf_has_openrc; then
        rc-service cloudflared start || warn "重启 cloudflared 失败，请手动检查"
      fi
    fi
  }

  cf_write_env_file() {
    local token="$1" proto="$2" edge_ip="$3" tname="${4:-}" tid="${5:-}"
    install -d -m 0700 "$CONF_DIR"
    {
      printf '# Managed by ops.sh (mode 600, do not expose)\n'
      [[ -n "$tname" ]] && printf '# TUNNEL_NAME=%s\n' "$tname"
      [[ -n "$tid" ]] && printf '# TUNNEL_ID=%s\n' "$tid"
      printf 'TUNNEL_TOKEN=%s\n' "$token"
      printf 'TUNNEL_TRANSPORT_PROTOCOL=%s\n' "$proto"
      printf 'TUNNEL_EDGE_IP_VERSION=%s\n' "$edge_ip"
    } > "$ENV_FILE"
    chmod 600 "$ENV_FILE"
  }

  cf_ensure_jq() {
    if command -v jq >/dev/null 2>&1; then
      return 0
    fi
    step "安装依赖 jq..."
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update && apt-get install -y jq
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y jq
    elif command -v yum >/dev/null 2>&1; then
      yum install -y jq
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache jq
    else
      err "未检测到 jq 且无法识别包管理器，请手动安装 jq。"
      return 1
    fi
  }

  # 通过 curl -K - 从 stdin 传递 Bearer Token，防止 API 令牌出现在 ps 命令行
  cf_api_call() {
    local api_token="$1" method="$2" endpoint="$3" data="${4:-}"
    local escaped="${api_token//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    if [[ -n "$data" ]]; then
      printf 'header = "Authorization: Bearer %s"\nheader = "Content-Type: application/json"\n' "$escaped" \
        | curl -sS --connect-timeout 10 --max-time 25 -K - -X "$method" \
            "https://api.cloudflare.com/client/v4${endpoint}" --data "$data"
    else
      printf 'header = "Authorization: Bearer %s"\nheader = "Content-Type: application/json"\n' "$escaped" \
        | curl -sS --connect-timeout 10 --max-time 25 -K - -X "$method" \
            "https://api.cloudflare.com/client/v4${endpoint}"
    fi
  }

  cf_api_provision_tunnel() {
    local __tok_var="$1" __name_var="$2" __id_var="$3"
    require_cmds curl || return 1
    cf_ensure_jq || return 1

    printf '\n'
    echo "API 令牌所需最小权限：帐户 -> Cloudflare Tunnel -> 编辑（以及 帐户设置 -> 读取 用于自动获取 Account ID）。"
    echo "注：本脚本仅在本次创建/获取隧道时使用 API 令牌，不会将 API 令牌保存到磁盘。"
    local __api_tok="" __resp=""
    while true; do
      read_secret __api_tok "请输入 Cloudflare API 令牌（隐藏输入）" || return 1
      [[ -n "$__api_tok" ]] || { warn "API 令牌不能为空"; continue; }
      step "验证 Cloudflare API 令牌..."
      if __resp="$(cf_api_call "$__api_tok" GET "/user/tokens/verify")" \
        && [[ "$(printf '%s' "$__resp" | jq -r '.success // false' 2>/dev/null)" == "true" ]]; then
        ok "Cloudflare API 令牌验证通过"
        break
      fi
      err "API 令牌验证失败：$(printf '%s' "$__resp" | jq -r '.errors[0].message // "请检查网络或令牌是否正确"' 2>/dev/null || echo '请求失败')"
      confirm_yn "是否重新输入 API 令牌？" Y || return 1
    done

    # 1. 自动读取账户列表并选择 Account ID
    step "读取 Cloudflare 账户列表..."
    local __acc_id="" __acc_name="" __acc_ids=() __acc_names=() __aid __aname
    __resp="$(cf_api_call "$__api_tok" GET "/accounts?per_page=50" || true)"
    if [[ "$(printf '%s' "$__resp" | jq -r '.success // false' 2>/dev/null)" == "true" ]]; then
      while IFS=$'\t' read -r __aid __aname; do
        [[ -n "$__aid" ]] || continue
        __acc_ids+=("$__aid")
        __acc_names+=("${__aname:-$__aid}")
      done < <(printf '%s' "$__resp" | jq -r '.result[] | "\(.id)\t\(.name)"')
    fi

    if (( ${#__acc_ids[@]} == 1 )); then
      __acc_id="${__acc_ids[0]}"
      __acc_name="${__acc_names[0]}"
      ok "自动选中账户：${__acc_name} (${__acc_id})"
    elif (( ${#__acc_ids[@]} > 1 )); then
      echo
      echo "检测到多个 Cloudflare 账户："
      local __i __pick
      for __i in "${!__acc_ids[@]}"; do
        printf '  %d) %s (%s)\n' "$((__i + 1))" "${__acc_names[$__i]}" "${__acc_ids[$__i]}"
      done
      echo "  0) 手动输入 Account ID"
      read_prompt __pick "请选择账户" "1" || return 1
      if [[ "$__pick" =~ ^[0-9]+$ ]] && (( __pick >= 1 && __pick <= ${#__acc_ids[@]} )); then
        __acc_id="${__acc_ids[$((__pick - 1))]}"
        __acc_name="${__acc_names[$((__pick - 1))]}"
        ok "已选择账户：${__acc_name} (${__acc_id})"
      fi
    else
      warn "未能自动读取账户列表（可能缺少 Account Settings: Read 权限），请手动输入 Account ID。"
    fi

    if [[ -z "$__acc_id" ]]; then
      read_prompt __acc_id "请输入 Cloudflare Account ID（32 位十六进制）" "" || return 1
      [[ "$__acc_id" =~ ^[0-9a-fA-F]{32}$ ]] || { err "Account ID 格式不合法"; return 1; }
    fi

    # 2. 拉取现有未删除隧道，默认以当前主机名作为隧道名
    local __tunnels_json=""
    __tunnels_json="$(cf_api_call "$__api_tok" GET "/accounts/${__acc_id}/cfd_tunnel?is_deleted=false&per_page=50" || true)"

    local __def_tname __tname="" __tid="" __ttok=""
    __def_tname="$(default_cf_tunnel_name)"

    while true; do
      printf '\n'
      read_prompt __tname "请输入隧道名称（默认当前主机名）" "$__def_tname" || return 1
      __tname="$(printf '%s' "$__tname" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
      [[ -n "$__tname" ]] || { warn "隧道名称不能为空"; continue; }

      # 检查是否已存在同名隧道
      local __exist_id="" __exist_status=""
      if [[ "$(printf '%s' "$__tunnels_json" | jq -r '.success // false' 2>/dev/null)" == "true" ]]; then
        __exist_id="$(printf '%s' "$__tunnels_json" | jq -r --arg n "$__tname" '.result[] | select(.name == $n) | .id' | head -n 1)"
        __exist_status="$(printf '%s' "$__tunnels_json" | jq -r --arg n "$__tname" '.result[] | select(.name == $n) | .status // "unknown"' | head -n 1)"
      fi

      if [[ -n "$__exist_id" ]]; then
        warn "检测到同名隧道已存在：${__tname} (ID: ${__exist_id}, 状态: ${__exist_status})"
        if confirm_yn "是否直接复用该隧道（通过 API 获取其运行 Token）？选 N 将重输新名称" Y; then
          step "通过 API 获取隧道 ${__tname} 的运行 Token..."
          __resp="$(cf_api_call "$__api_tok" GET "/accounts/${__acc_id}/cfd_tunnel/${__exist_id}/token" || true)"
          __ttok="$(printf '%s' "$__resp" | parse_cf_tunnel_token_json 2>/dev/null || true)"
          if [[ -z "$__ttok" ]]; then
            err "获取隧道 Token 失败：$(printf '%s' "$__resp" | jq -r '.errors[0].message // "权限不足或接口异常"' 2>/dev/null || echo '请求失败')"
            return 1
          fi
          __tid="$__exist_id"
          ok "已获取现有隧道 Token：${__tname} (${__tid})"
          break
        else
          continue
        fi
      fi

      # 创建新的远程托管隧道（config_src: cloudflare）
      step "通过 API 创建 Cloudflare 隧道：${__tname}..."
      local __payload
      __payload="$(jq -n --arg name "$__tname" '{name: $name, config_src: "cloudflare"}')"
      __resp="$(cf_api_call "$__api_tok" POST "/accounts/${__acc_id}/cfd_tunnel" "$__payload" || true)"
      if [[ "$(printf '%s' "$__resp" | jq -r '.success // false' 2>/dev/null)" != "true" ]]; then
        err "创建隧道失败：$(printf '%s' "$__resp" | jq -r '.errors[0].message // "未知错误"' 2>/dev/null || echo '请求失败')"
        return 1
      fi

      __tid="$(printf '%s' "$__resp" | jq -r '.result.id // empty')"
      __ttok="$(printf '%s' "$__resp" | parse_cf_tunnel_token_json 2>/dev/null || true)"
      if [[ -z "$__ttok" && -n "$__tid" ]]; then
        __resp="$(cf_api_call "$__api_tok" GET "/accounts/${__acc_id}/cfd_tunnel/${__tid}/token" || true)"
        __ttok="$(printf '%s' "$__resp" | parse_cf_tunnel_token_json 2>/dev/null || true)"
      fi
      if [[ -z "$__ttok" ]]; then
        err "隧道已创建（ID: ${__tid:-unknown}），但未能提取运行 Token。"
        return 1
      fi
      ok "隧道创建成功：${__tname} (ID: ${__tid})"
      break
    done

    __api_tok=""
    printf -v "$__tok_var" '%s' "$__ttok"
    printf -v "$__name_var" '%s' "$__tname"
    printf -v "$__id_var" '%s' "$__tid"
  }

  cf_install_service() {
    local proto="$1" edge_ip="$2"
    local extra_args=""
    [[ "$proto" != "auto" ]] && extra_args+=" --protocol ${proto}"
    [[ "$edge_ip" != "auto" ]] && extra_args+=" --edge-ip-version ${edge_ip}"

    if cf_has_systemd; then
      step "写入 systemd 服务：${UNIT_FILE}（凭据经 EnvironmentFile 隔离，不暴露于 ps）"
      cat > "$UNIT_FILE" <<EOF
[Unit]
Description=Cloudflare Tunnel (cloudflared)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${ENV_FILE}
ExecStart=${BIN_PATH} --no-autoupdate${extra_args} tunnel run
Restart=on-failure
RestartSec=5s
LimitNOFILE=65535
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
      chmod 644 "$UNIT_FILE"
      systemctl daemon-reload
      systemctl enable cloudflared
      systemctl restart cloudflared
      sleep 2
      if systemctl is-active --quiet cloudflared; then
        ok "cloudflared systemd 服务已启动并设为开机自启！"
      else
        warn "cloudflared 启动异常，最近日志如下："
        journalctl -u cloudflared -n 20 --no-pager || true
        return 1
      fi
    elif cf_has_openrc; then
      step "写入 OpenRC 服务：${OPENRC_FILE}"
      cat > "$OPENRC_FILE" <<EOF
#!/sbin/openrc-run
description="Cloudflare Tunnel (cloudflared)"
command="${BIN_PATH}"
command_args="--no-autoupdate${extra_args} tunnel run"
command_background="yes"
pidfile="/run/cloudflared.pid"
output_log="${OPENRC_LOG}"
error_log="${OPENRC_LOG}"

depend() {
    need net
    after firewall
}

start_pre() {
    if [ -r "${ENV_FILE}" ]; then
        set -a
        . "${ENV_FILE}"
        set +a
    fi
}
EOF
      chmod 755 "$OPENRC_FILE"
      rc-update add cloudflared default >/dev/null 2>&1 || true
      rc-service cloudflared restart
      sleep 2
      if rc-service cloudflared status >/dev/null 2>&1; then
        ok "cloudflared OpenRC 服务已启动并设为开机自启（日志：${OPENRC_LOG}）！"
      else
        warn "cloudflared 启动异常，最近日志如下："
        tail -n 20 "$OPENRC_LOG" 2>/dev/null || true
        return 1
      fi
    else
      warn "未检测到 systemd 或 OpenRC，已保存凭据到 ${ENV_FILE}，请手动以后台方式运行："
      echo "  set -a; . ${ENV_FILE}; set +a; ${BIN_PATH} --no-autoupdate${extra_args} tunnel run"
    fi
  }

  cf_pick_transport() {
    local __proto_var="$1" __ip_var="$2"
    local __p_choice __i_choice __p_val="auto" __i_val="auto"
    printf '\n选择隧道传输协议：\n'
    echo "  1) auto  （默认，自动协商 QUIC / HTTP2）"
    echo "  2) http2 （仅 TCP/HTTP2，UDP 7844 被限速或阻断的机器推荐）"
    echo "  3) quic  （强制 UDP/QUIC）"
    read_prompt __p_choice "选择 [1-3]" "1" || return 1
    case "$__p_choice" in
      1) __p_val="auto" ;;
      2) __p_val="http2" ;;
      3) __p_val="quic" ;;
      *) err "无效选项"; return 1 ;;
    esac

    printf '\n选择连接 Cloudflare 边缘节点的 IP 协议栈：\n'
    echo "  1) auto（自动）"
    echo "  2) 4   （仅 IPv4）"
    echo "  3) 6   （仅 IPv6，纯 IPv6 VPS 推荐）"
    read_prompt __i_choice "选择 [1-3]" "1" || return 1
    case "$__i_choice" in
      1) __i_val="auto" ;;
      2) __i_val="4" ;;
      3) __i_val="6" ;;
      *) err "无效选项"; return 1 ;;
    esac

    printf -v "$__proto_var" '%s' "$__p_val"
    printf -v "$__ip_var" '%s' "$__i_val"
  }

  cf_show_status() {
    local bin_cur="未安装" svc_state="未配置" tname_note=""
    if bin_cur="$(cf_detect_bin 2>/dev/null)"; then
      bin_cur="$("$bin_cur" --version 2>/dev/null | head -n 1 || echo "$bin_cur")"
    else
      bin_cur="未安装"
    fi
    if cf_has_systemd && systemctl list-unit-files cloudflared.service --no-legend 2>/dev/null | grep -q '^cloudflared\.service'; then
      svc_state="systemd ($(systemctl is-active cloudflared 2>/dev/null || echo unknown))"
    elif cf_has_openrc && [[ -x "$OPENRC_FILE" ]]; then
      rc-service cloudflared status >/dev/null 2>&1 && svc_state="OpenRC (running)" || svc_state="OpenRC (stopped)"
    fi
    if [[ -r "$ENV_FILE" ]]; then
      local saved_name
      saved_name="$(sed -n 's/^# TUNNEL_NAME=//p' "$ENV_FILE" | head -n 1)"
      [[ -n "$saved_name" ]] && tname_note=" | 隧道 ${saved_name}"
    fi
    printf '%s当前状态：二进制 %s | 服务 %s%s%s\n' "$C_DIM" "$bin_cur" "$svc_state" "$tname_note" "$C_RESET"
  }

  printf '\n%s=== Cloudflare Tunnel (cloudflared) 管理 ===%s\n' "$C_BOLD" "$C_RESET"
  cf_show_status
  printf '\n'
  echo "1) API 令牌一键创建/复用永久隧道（推荐，默认主机名作为隧道名）"
  echo "2) 手动粘贴 Tunnel Token 配置永久隧道"
  echo "3) 临时内网穿透（Quick Tunnel / trycloudflare.com，免账号）"
  echo "4) 查看隧道状态与最近日志"
  echo "5) 修改传输协议 / IP 协议栈并重启（auto/http2/quic, IPv4/IPv6）"
  echo "6) 启动 / 停止 / 重启隧道服务"
  echo "7) 更新 cloudflared 到最新版"
  echo "8) 卸载隧道服务并清理配置"
  echo "0) 返回"

  local op
  read_prompt op "请选择操作" "1" || return 1

  case "$op" in
    1)
      require_root || return 1
      cf_install_binary 0 || return 1
      local token="" tname="" tid="" proto="" edge_ip=""
      cf_api_provision_tunnel token tname tid || return 1
      cf_pick_transport proto edge_ip || return 1
      cf_write_env_file "$token" "$proto" "$edge_ip" "$tname" "$tid"
      token=""
      cf_install_service "$proto" "$edge_ip" || return 1
      echo
      ok "隧道已上线：名称=${tname} | ID=${tid}"
      msg "提示：现在可以直接在 Cloudflare Zero Trust -> Networks -> Tunnels -> ${tname} 添加 Public Hostname 路由。"
      ;;

    2)
      require_root || return 1
      cf_install_binary 0 || return 1
      printf '\n'
      echo "在 Cloudflare Zero Trust -> Networks -> Tunnels 创建隧道后，"
      echo "可直接粘贴 Token（eyJ...），也可直接粘贴整条 cloudflared service install ... 命令。"
      local raw_token token proto edge_ip
      read_secret raw_token "请粘贴 Tunnel Token 或安装命令（隐藏输入）" || return 1
      if ! token="$(extract_cf_tunnel_token "$raw_token")"; then
        err "无法识别有效的 Cloudflare Tunnel Token（请确认已完整复制）。"
        return 1
      fi
      raw_token=""

      cf_pick_transport proto edge_ip || return 1
      cf_write_env_file "$token" "$proto" "$edge_ip"
      token=""
      cf_install_service "$proto" "$edge_ip" || return 1
      echo
      msg "提示：公网域名路由（Public Hostname）请在 Cloudflare Zero Trust 控制台直接配置，无需重启本机服务。"
      ;;

    3)
      local bin_run=""
      if ! bin_run="$(cf_detect_bin 2>/dev/null)"; then
        msg "尚未安装 cloudflared，正在安装..."
        cf_install_binary 0 || return 1
        bin_run="$BIN_PATH"
      fi
      local target_url q_proto="auto" q_choice
      read_prompt target_url "本地目标地址（如 http://127.0.0.1:8080）" "http://127.0.0.1:8080" || return 1
      [[ "$target_url" =~ ^https?://[^[:space:]]+$ ]] || { err "目标地址需以 http:// 或 https:// 开头"; return 1; }
      printf '协议：1) auto  2) http2  3) quic\n'
      read_prompt q_choice "选择 [1-3]" "1" || return 1
      case "$q_choice" in
        1) q_proto="auto" ;;
        2) q_proto="http2" ;;
        3) q_proto="quic" ;;
        *) err "无效选项"; return 1 ;;
      esac
      msg "正在启动临时隧道（生成 *.trycloudflare.com 域名，按 Ctrl+C 停止并返回）..."
      local q_args=(--no-autoupdate tunnel --url "$target_url")
      [[ "$q_proto" != "auto" ]] && q_args=(--no-autoupdate --protocol "$q_proto" tunnel --url "$target_url")
      (
        trap 'exit 0' INT
        "$bin_run" "${q_args[@]}"
      ) || true
      ;;

    4)
      if cf_has_systemd; then
        systemctl --no-pager status cloudflared 2>/dev/null \
          | sed -E 's#(--token[[:space:]=]+)[^[:space:]]+#\1***#g' || true
        printf '\n%s[最近 25 条日志]%s\n' "$C_CYAN" "$C_RESET"
        journalctl -u cloudflared -n 25 --no-pager 2>/dev/null || true
      elif cf_has_openrc; then
        [[ -x "$OPENRC_FILE" ]] && rc-service cloudflared status || echo "OpenRC 服务未安装"
        printf '\n%s[%s 最近 25 行]%s\n' "$C_CYAN" "$OPENRC_LOG" "$C_RESET"
        tail -n 25 "$OPENRC_LOG" 2>/dev/null || echo "（暂无日志）"
      else
        warn "未检测到 systemd 或 OpenRC，当前进程："
        pgrep -a cloudflared 2>/dev/null | sed -E 's#(--token[[:space:]=]+)[^[:space:]]+#\1***#g' || echo "（未运行）"
      fi
      ;;

    5)
      require_root || return 1
      [[ -f "$ENV_FILE" ]] || { err "未找到 ${ENV_FILE}，请先使用选项 1 或 2 配置永久隧道。"; return 1; }
      local cur_bin
      cur_bin="$(cf_detect_bin)" || { err "未找到 cloudflared 二进制"; return 1; }
      BIN_PATH="$cur_bin"
      local TUNNEL_TOKEN="" TUNNEL_TRANSPORT_PROTOCOL="auto" TUNNEL_EDGE_IP_VERSION="auto"
      local saved_name saved_id
      saved_name="$(sed -n 's/^# TUNNEL_NAME=//p' "$ENV_FILE" | head -n 1)"
      saved_id="$(sed -n 's/^# TUNNEL_ID=//p' "$ENV_FILE" | head -n 1)"
      # shellcheck disable=SC1090
      source "$ENV_FILE"
      [[ -n "$TUNNEL_TOKEN" ]] || { err "${ENV_FILE} 中缺少 TUNNEL_TOKEN"; return 1; }
      echo "当前设置：协议=${TUNNEL_TRANSPORT_PROTOCOL:-auto}，边缘 IP=${TUNNEL_EDGE_IP_VERSION:-auto}"
      local new_proto new_ip
      cf_pick_transport new_proto new_ip || return 1
      cf_write_env_file "$TUNNEL_TOKEN" "$new_proto" "$new_ip" "$saved_name" "$saved_id"
      TUNNEL_TOKEN=""
      cf_install_service "$new_proto" "$new_ip"
      ;;

    6)
      require_root || return 1
      echo "1) 启动  2) 停止  3) 重启  0) 返回"
      local act
      read_prompt act "选择 [0-3]" "3" || return 1
      local cmd=""
      case "$act" in
        1) cmd="start" ;;
        2) cmd="stop" ;;
        3) cmd="restart" ;;
        0) return 0 ;;
        *) err "无效选择"; return 1 ;;
      esac
      if cf_has_systemd; then
        systemctl "$cmd" cloudflared && ok "已执行 systemctl ${cmd} cloudflared"
      elif cf_has_openrc; then
        rc-service cloudflared "$cmd" && ok "已执行 rc-service cloudflared ${cmd}"
      else
        err "未检测到 systemd 或 OpenRC"
        return 1
      fi
      ;;

    7)
      require_root || return 1
      cf_install_binary 1
      ;;

    8)
      require_root || return 1
      confirm_yn "确认停止并卸载 cloudflared 服务与凭据配置？" N || { msg "已取消"; return 0; }
      if cf_has_systemd; then
        systemctl stop cloudflared >/dev/null 2>&1 || true
        systemctl disable cloudflared >/dev/null 2>&1 || true
        rm -f "$UNIT_FILE" /etc/systemd/system/cloudflared-update.service /etc/systemd/system/cloudflared-update.timer
        systemctl daemon-reload
      elif cf_has_openrc; then
        rc-service cloudflared stop >/dev/null 2>&1 || true
        rc-update del cloudflared default >/dev/null 2>&1 || true
        rm -f "$OPENRC_FILE"
      fi
      rm -f "$ENV_FILE"
      if confirm_yn "是否同时删除 /usr/local/bin/cloudflared 二进制文件？" N; then
        rm -f /usr/local/bin/cloudflared
      fi
      ok "Cloudflare Tunnel 服务与凭据已清理。"
      ;;

    0) msg "返回主菜单" ;;
    *) err "无效选择"; return 1 ;;
  esac
}

# ==============================================================================
# 主菜单与 CLI 调度
# ==============================================================================
print_banner() {
  local host os_name arch cc disk_info swap_info user_tag
  host="$(hostname 2>/dev/null || echo 'unknown')"
  os_name="$(detect_os_name)"
  arch="$(uname -m)"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '-')"
  disk_info="$(df_root_line -h | awk '{print $3 "/" $2 " (" $5 ")"}')"
  swap_info="$(get_swap_compact)"
  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    user_tag="${C_GREEN}root${C_RESET}"
  else
    user_tag="${C_YELLOW}$(id -un 2>/dev/null || echo non-root)${C_RESET}"
  fi

  printf '\n%s=====================================================%s\n' "$C_BLUE" "$C_RESET"
  printf '%s  VPS 运维工具箱 v%s%s   [%s@%s]\n' "$C_BOLD" "$OPS_VERSION" "$C_RESET" "$user_tag" "$host"
  printf '%s  %s | %s | BBR:%s | 磁盘:%s | Swap:%s%s\n' \
    "$C_DIM" "$os_name" "$arch" "$cc" "${disk_info:--}" "${swap_info:--}" "$C_RESET"
  printf '%s=====================================================%s\n' "$C_BLUE" "$C_RESET"
  cat <<'MENU'
  [系统基础与安全]
   1) 修改主机名               2) 瘦身拳（系统/日志/Docker 清理）
   3) 开启 TCP BBR             4) Swap 交互式管理（增/改/删）
   7) LinuxMirrors 一键换源   12) 系统信息与状态速查
  14) SSH 安全配置（端口/密码/密钥） 15) 查询 SSH 日志（美化输出）

  [网络与代理]
   5) SpeedTest 测速（可即用即删） 6) 快速 GOST 代理管理 (SOCKS5/HTTP)
   8) Cloudflare DDNS 管理         9) 终端代理引导式配置 (v3.1)
  11) NodeQuality 测试            16) Cloudflare Tunnel (CF 隧道)

  [容器与工具]
  10) 安装 Docker             13) 安装/更新全局命令 (ops)
   0) 退出
MENU
  printf '%s-----------------------------------------------------%s\n' "$C_BLUE" "$C_RESET"
}

run_module_isolated() {
  local fn="$1"
  ( "$fn" )
  return $?
}

usage() {
  cat <<EOF
VPS 运维工具箱 v${OPS_VERSION}

用法:
  ops.sh                  进入交互式菜单
  ops.sh <subcommand>     直接执行指定模块

可用子命令:
  hostname      修改主机名
  slim          系统瘦身拳
  bbr           开启 TCP BBR
  swap          Swap 交互式管理
  speedtest     Ookla SpeedTest（支持临时测速用完即删 / 永久安装 / 卸载）
  gost          GOST 实例管理（默认低权限用户运行）
  mirror        LinuxMirrors 换源
  ddns          Cloudflare DDNS 安装与管理
  proxy         终端代理引导式配置 v3.1
  docker        安装 Docker（含可选日志轮转配置）
  nodequality   NodeQuality 测试
  status        系统信息与状态速查
  install-self  安装/更新脚本到 /usr/local/bin/ops（别名: update）
  ssh           SSH 安全配置（改端口/改密码/密钥登录/防锁死）
  sshlog        查询 SSH 登录日志（美化输出/统计/实时跟踪）
  tunnel        Cloudflare Tunnel (cloudflared) 安装与管理（别名: cf-tunnel）
  -h, --help    显示本帮助
  -v, --version 显示版本号
EOF
}

dispatch_subcommand() {
  case "$1" in
    1|hostname)    run_module_isolated mod_hostname ;;
    2|slim)        run_module_isolated mod_slim ;;
    3|bbr)         run_module_isolated mod_bbr ;;
    4|swap)        run_module_isolated mod_swap ;;
    5|speedtest)   run_module_isolated mod_speedtest ;;
    6|gost)        run_module_isolated mod_gost ;;
    7|mirror)      run_module_isolated mod_mirror ;;
    8|ddns)        run_module_isolated mod_ddns ;;
    9|proxy)       run_module_isolated mod_proxy ;;
    10|docker)     run_module_isolated mod_docker ;;
    11|nodequality) run_module_isolated mod_nodequality ;;
    12|status)     run_module_isolated mod_status ;;
    13|install-self|update) run_module_isolated mod_install_self ;;
    14|ssh|ssh-config) run_module_isolated mod_ssh_config ;;
    15|sshlog|ssh-logs) run_module_isolated mod_ssh_logs ;;
    16|tunnel|cf-tunnel|cloudflared) run_module_isolated mod_cf_tunnel ;;
    -h|--help|help) usage ;;
    -v|--version)  echo "ops.sh v${OPS_VERSION}" ;;
    *)
      err "未知子命令: $1"
      usage
      return 1
      ;;
  esac
}

interactive_loop() {
  local choice rc
  while true; do
    print_banner
    read_prompt choice "请输入功能编号" "0" || { printf '\n'; break; }
    case "$choice" in
      0|q|Q|exit)
        msg "已退出运维工具箱。"
        break
        ;;
      1|2|3|4|5|6|7|8|9|10|11|12|13|14|15|16)
        dispatch_subcommand "$choice"
        rc=$?
        if (( rc != 0 )); then
          warn "操作未完成（退出码: ${rc}）"
        fi
        pause_enter
        ;;
      *)
        warn "无效编号：${choice}"
        ;;
    esac
  done
}

main() {
  init_tty
  if (( $# > 0 )); then
    dispatch_subcommand "$1"
  else
    interactive_loop
  fi
}

# 允许测试脚本设置 OPS_SOURCE_ONLY=1 后 source，同时兼容 curl ... | bash 执行
if [[ "${OPS_SOURCE_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
