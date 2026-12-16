#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPS_SH="${ROOT_DIR}/ops.sh"

PASS=0
FAIL=0

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf '[PASS] %s\n' "$name"
    PASS=$((PASS + 1))
  else
    printf '[FAIL] %s: expected=%q actual=%q\n' "$name" "$expected" "$actual" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_ok() {
  local name="$1"
  shift
  if "$@"; then
    printf '[PASS] %s\n' "$name"
    PASS=$((PASS + 1))
  else
    printf '[FAIL] %s (command failed)\n' "$name" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_fail() {
  local name="$1"
  shift
  if "$@"; then
    printf '[FAIL] %s (expected failure but succeeded)\n' "$name" >&2
    FAIL=$((FAIL + 1))
  else
    printf '[PASS] %s\n' "$name"
    PASS=$((PASS + 1))
  fi
}

echo "=== 1. 语法与内嵌脚本安全检查 ==="
assert_ok "ops.sh bash -n" bash -n "$OPS_SH"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT
awk '/^    cat > "\$INSTALL_PATH" <<\x27SCRIPT\x27$/{flag=1; next} /^SCRIPT$/{flag=0} flag' "$OPS_SH" > "${TMP_DIR}/cf-ddns.sh"
assert_ok   "extracted cf-ddns.sh non-empty" test -s "${TMP_DIR}/cf-ddns.sh"
assert_ok   "extracted cf-ddns.sh bash -n" bash -n "${TMP_DIR}/cf-ddns.sh"
assert_ok   "cf-ddns uses curl -K - for token" grep -q -- "-K -" "${TMP_DIR}/cf-ddns.sh"
assert_fail "cf-ddns does not pass Bearer in -H arg" grep -q -- '-H "Authorization: Bearer' "${TMP_DIR}/cf-ddns.sh"
assert_ok   "cf-ddns compares old_proxied" grep -q 'old_proxied' "${TMP_DIR}/cf-ddns.sh"
assert_ok   "cf-ddns supports state cache & --force" grep -q 'LAST_IPV4' "${TMP_DIR}/cf-ddns.sh"

# 测试 cf-ddns 的域名列表选择与主机名默认前缀/智能补全
ddns_helper_check="$(bash -c "
  set -euo pipefail
  CF_DDNS_SOURCE_ONLY=1 source '${TMP_DIR}/cf-ddns.sh'
  [[ \"\$(resolve_record_name 'hkbn' 'leoknox.de')\" == 'hkbn.leoknox.de' ]]
  [[ \"\$(resolve_record_name 'hkbn.leoknox.de' 'leoknox.de')\" == 'hkbn.leoknox.de' ]]
  [[ \"\$(resolve_record_name 'HK-01.' 'leoknox.de')\" == 'hk-01.leoknox.de' ]]
  [[ \"\$(resolve_record_name '@' 'leoknox.de')\" == 'leoknox.de' ]]
  [[ \"\$(resolve_record_name 'leoknox.de' 'leoknox.de')\" == 'leoknox.de' ]]
  # 模拟 Cloudflare /zones 响应测试 select_zone
  if command -v jq >/dev/null 2>&1; then
    TTY_FD=0
    cf_request() {
      printf '{\"success\":true,\"result\":[{\"id\":\"z111\",\"name\":\"leoknox.de\"},{\"id\":\"z222\",\"name\":\"example.org\"}]}'
    }
    select_zone <<< '2' >/dev/null
    [[ \"\$ZONE_ID\" == 'z222' && \"\$ZONE_NAME\" == 'example.org' ]]
  fi
  echo OK
")"
assert_eq "cf-ddns resolve_record_name & select_zone" "OK" "$ddns_helper_check"

echo
echo "=== 2. 纯函数单元测试 ==="
OPS_SOURCE_ONLY=1 source "$OPS_SH"

assert_ok   "hostname valid: hk-hytron-01" is_valid_hostname "hk-hytron-01"
assert_ok   "hostname valid: a"            is_valid_hostname "a"
assert_fail "hostname invalid: uppercase"  is_valid_hostname "HK-01"
assert_fail "hostname invalid: leading -"  is_valid_hostname "-abc"
assert_fail "hostname invalid: trailing -" is_valid_hostname "abc-"
assert_fail "hostname invalid: space"      is_valid_hostname "a b"

assert_ok   "ipv4 valid: 1.2.3.4"          is_valid_ipv4 "1.2.3.4"
assert_fail "ipv4 invalid: 256.1.1.1"      is_valid_ipv4 "256.1.1.1"
assert_fail "ipv4 invalid: text"           is_valid_ipv4 "not-an-ip"
assert_ok   "ipv6 valid: 2001:db8::1"      is_valid_ipv6 "2001:db8::1"
assert_fail "ipv6 invalid: html error"     is_valid_ipv6 "<html>:error</html>"

assert_eq "parse_size_to_mb 1G"    "1024" "$(parse_size_to_mb "1G")"
assert_eq "parse_size_to_mb 2gb"   "2048" "$(parse_size_to_mb "2gb")"
assert_eq "parse_size_to_mb 512M"  "512"  "$(parse_size_to_mb "512M")"
assert_eq "parse_size_to_mb 1024"  "1024" "$(parse_size_to_mb "1024")"
assert_fail "parse_size_to_mb 0G"  parse_size_to_mb "0G"
assert_fail "parse_size_to_mb abc" parse_size_to_mb "abc"

assert_eq "urlencode special chars" "p%40ss%3A%2F%3F%23%27%201" "$(urlencode "p@ss:/?#' 1")"
assert_eq "shell_quote_single"      "'a'\\''b'"                  "$(shell_quote_single "a'b")"
assert_eq "mask_proxy_url with auth" "socks5h://leo:******@[2001:db8::1]:10808" \
  "$(mask_proxy_url "socks5h://leo:s3cr%40t@[2001:db8::1]:10808")"
assert_eq "mask_proxy_url no auth"   "http://192.168.1.2:7890" \
  "$(mask_proxy_url "http://192.168.1.2:7890")"

# 测试 sync_hosts_file
HOSTS_TMP="${TMP_DIR}/hosts"
printf '127.0.0.1 localhost old-vps\n127.0.1.1 old-vps\n::1 localhost\n' > "$HOSTS_TMP"
sync_hosts_file "$HOSTS_TMP" "old-vps" "hk-hytron-01"
assert_ok   "sync_hosts updates 127.0.0.1 old name" grep -qx "127.0.0.1 localhost hk-hytron-01" "$HOSTS_TMP"
assert_ok   "sync_hosts updates 127.0.1.1"          grep -qx "127.0.1.1 hk-hytron-01" "$HOSTS_TMP"
assert_fail "sync_hosts removes old hostname"       grep -q "old-vps" "$HOSTS_TMP"

echo
echo "=== 3. CLI 调度、管道与 SpeedTest 临时模式检查 ==="
ver_out="$(bash "$OPS_SH" --version)"
assert_eq "CLI --version" "ops.sh v1.5.0" "$ver_out"

pipe_ver="$(cat "$OPS_SH" | bash -s -- --version)"
assert_eq "Piped bash -s -- --version" "ops.sh v1.5.0" "$pipe_ver"

help_out="$(bash "$OPS_SH" --help)"
assert_ok "CLI --help contains swap" grep -q "swap" <<< "$help_out"
assert_fail "CLI unknown subcommand fails" bash "$OPS_SH" nonexistent-cmd >/dev/null 2>&1

menu_out="$(printf '0\n' | OPS_USE_STDIN=1 bash "$OPS_SH")"
assert_ok "Interactive menu renders and exits on 0" grep -q "已退出运维工具箱" <<< "$menu_out"

status_out="$(printf 'n\n' | OPS_USE_STDIN=1 bash "$OPS_SH" status)"
assert_ok "status module prints hostname" grep -q "主机名" <<< "$status_out"

speedtest_out="$(printf '0\n' | OPS_USE_STDIN=1 bash "$OPS_SH" speedtest)"
assert_ok "speedtest offers temp auto-delete mode or existing menu" grep -Eq "临时下载并测速|直接测速" <<< "$speedtest_out"

echo
echo "=== 4. 终端代理模块 (mod_proxy v3.1) 沙盒端到端测试 ==="
FAKE_HOME="${TMP_DIR}/home"
mkdir -p "$FAKE_HOME"
printf '# existing user config\nexport FOO=bar\n' > "${FAKE_HOME}/.bashrc"

# 模式 3：IPv6 + 含特殊字符密码认证 + 跳过联网测试
printf '1\n[2001:db8::1]\n10808\n1\ny\nuser@1\np@ss:w'\''d\nlocalhost,127.0.0.1\n3\nn\n' \
  | HOME="$FAKE_HOME" SHELL="/bin/bash" OPS_USE_STDIN=1 bash "$OPS_SH" proxy >/dev/null

ENV_FILE="${FAKE_HOME}/.config/terminal-proxy/env"
assert_ok   "proxy mode 3 created env file" test -f "$ENV_FILE"
assert_ok   "proxy mode 3 wrote marker to bashrc" grep -q "TERMINAL_PROXY_V3_MANAGED" "${FAKE_HOME}/.bashrc"
assert_fail "proxy mode 3 keeps password OUT of bashrc" grep -q "p%40ss" "${FAKE_HOME}/.bashrc"
assert_ok   "proxy mode 3 keeps password IN 600 env file" grep -q "p%40ss%3Aw%27d" "$ENV_FILE"
assert_fail "proxy_test does not pass -4/-6 to curl" grep -Eq 'curl -[46]' "${FAKE_HOME}/.bashrc"
assert_ok   "proxy mode 3 preserved existing line" grep -q "export FOO=bar" "${FAKE_HOME}/.bashrc"
assert_ok   "proxy mode 3 generated bash-valid rc" bash -n "${FAKE_HOME}/.bashrc"
assert_ok   "proxy mode 3 generated POSIX sh/ash-valid rc" sh -n "${FAKE_HOME}/.bashrc"

# 验证权限为 600
env_perm="$(stat -f '%Lp' "$ENV_FILE" 2>/dev/null || stat -c '%a' "$ENV_FILE")"
assert_eq "proxy env file permission is 600" "600" "$env_perm"

# 实际 source 生成的 .bashrc 并测试 proxy_on / 动态 proxy_status / proxy_off
proxy_check="$(bash -c "
  set -e
  source '${FAKE_HOME}/.bashrc'
  proxy_on >/dev/null
  [[ \"\$ALL_PROXY\" == 'socks5h://user%401:p%40ss%3Aw%27d@[2001:db8::1]:10808' ]]
  [[ -z \"\${TERMINAL_PROXY_URL:-}\" ]]
  [[ \"\$NO_PROXY\" == 'localhost,127.0.0.1' ]]
  st_on=\$(proxy_status)
  grep -q '状态       : ON' <<< \"\$st_on\"
  grep -q '当前代理   : socks5h://user%401:\*\*\*\*\*\*@\[2001:db8::1\]:10808' <<< \"\$st_on\"
  # 验证动态读取当前环境变量而非静态写死值
  export ALL_PROXY='http://alice:secret99@10.0.0.1:8080'
  st_dyn=\$(proxy_status)
  grep -q '当前代理   : http://alice:\*\*\*\*\*\*@10.0.0.1:8080' <<< \"\$st_dyn\"
  proxy_off >/dev/null
  [[ -z \"\${ALL_PROXY:-}\" ]]
  st_off=\$(proxy_status)
  grep -q '状态       : OFF' <<< \"\$st_off\"
  echo OK
")"
assert_eq "proxy_on/dynamic status/off lifecycle (bash)" "OK" "$proxy_check"

# zsh 兼容性测试（如果系统有 zsh）
if command -v zsh >/dev/null 2>&1; then
  zsh_check="$(zsh -c "
    set -e
    source '${FAKE_HOME}/.bashrc'
    proxy_on >/dev/null
    [[ \"\$ALL_PROXY\" == 'socks5h://user%401:p%40ss%3Aw%27d@[2001:db8::1]:10808' ]]
    proxy_status | grep -q '状态       : ON'
    proxy_off >/dev/null
    [[ -z \"\${ALL_PROXY:-}\" ]]
    echo OK
  ")"
  assert_eq "proxy_on/status/off lifecycle (zsh)" "OK" "$zsh_check"
fi

# 模式 2：覆盖更新（不应出现重复 marker 块）
printf '1\n192.168.31.134\n7890\n3\nn\n\n2\nn\n' \
  | HOME="$FAKE_HOME" SHELL="/bin/bash" OPS_USE_STDIN=1 bash "$OPS_SH" proxy >/dev/null
marker_count="$(grep -c ">>> TERMINAL_PROXY_V3_MANAGED >>>" "${FAKE_HOME}/.bashrc")"
assert_eq "proxy mode 2 replaces old block without duplication" "1" "$marker_count"
assert_ok "proxy mode 2 writes http URL to env file" grep -q "TERMINAL_PROXY_URL='http://192.168.31.134:7890'" "$ENV_FILE"

# 入口选项 2：清理配置块与凭据文件
printf '2\n' \
  | HOME="$FAKE_HOME" SHELL="/bin/bash" OPS_USE_STDIN=1 bash "$OPS_SH" proxy >/dev/null
assert_fail "proxy cleanup removes marker" grep -q "TERMINAL_PROXY_V3_MANAGED" "${FAKE_HOME}/.bashrc"
assert_fail "proxy cleanup deletes env file" test -e "$ENV_FILE"
assert_ok   "proxy cleanup keeps original user config" grep -q "export FOO=bar" "${FAKE_HOME}/.bashrc"

echo
echo "=== 5. SSH 安全配置辅助函数与日志美化解析测试 ==="
assert_ok   "valid ed25519 pubkey" is_valid_ssh_pubkey "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyDataForTestingOnly1234567890 user@host"
assert_ok   "valid rsa pubkey"     is_valid_ssh_pubkey "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDMockKeyDataForTestingOnly1234567890"
assert_fail "invalid pubkey text"  is_valid_ssh_pubkey "not-a-valid-ssh-key"

SSHD_TEST_CONF="${TMP_DIR}/01-ops-ssh.conf"
upsert_sshd_option "$SSHD_TEST_CONF" "Port" "22222"
upsert_sshd_option "$SSHD_TEST_CONF" "PasswordAuthentication" "no"
upsert_sshd_option "$SSHD_TEST_CONF" "Port" "23456"
port_cnt="$(grep -c '^Port ' "$SSHD_TEST_CONF")"
assert_eq "upsert_sshd_option deduplicates Port" "1" "$port_cnt"
assert_ok "upsert_sshd_option updates Port to 23456" grep -qx "Port 23456" "$SSHD_TEST_CONF"
assert_ok "upsert_sshd_option preserves PasswordAuthentication" grep -qx "PasswordAuthentication no" "$SSHD_TEST_CONF"

# 构造混合 ISO (journalctl) 与 syslog (auth.log) 格式的 SSH 日志测试美化输出
SAMPLE_SSH_LOG="${TMP_DIR}/ssh.log"
cat > "$SAMPLE_SSH_LOG" <<'LOGEOF'
2026-11-24T09:10:01+0800 vps sshd[101]: Accepted publickey for root from 203.0.113.10 port 51234 ssh2
2026-11-24T09:11:02+0800 vps sshd[102]: Failed password for root from 198.51.100.77 port 44111 ssh2
2026-11-24T09:11:05+0800 vps sshd[103]: Failed password for invalid user admin from 198.51.100.77 port 44112 ssh2
Nov 24 09:12:09 vps sshd[104]: Invalid user testuser from 198.51.100.88 port 50001
Nov 24 09:15:30 vps sshd[105]: Accepted password for leo from 203.0.113.20 port 60001 ssh2
LOGEOF

ssh_summary="$(render_ssh_log_report summary < "$SAMPLE_SSH_LOG")"
assert_ok "ssh log summary shows 2 accepted" grep -q "成功登录: .*2" <<< "$ssh_summary"
assert_ok "ssh log summary shows 1 fail"     grep -q "认证失败: .*1" <<< "$ssh_summary"
assert_ok "ssh log summary shows 2 invalid"  grep -q "非法用户: .*2" <<< "$ssh_summary"
assert_ok "ssh log summary ranks top IP 198.51.100.77" grep -q "1. 198.51.100.77" <<< "$ssh_summary"

ssh_accepted="$(render_ssh_log_report accepted "" 10 < "$SAMPLE_SSH_LOG")"
assert_ok   "ssh log accepted includes root" grep -q "203.0.113.10" <<< "$ssh_accepted"
assert_fail "ssh log accepted excludes failed IP" grep -q "198.51.100.77" <<< "$ssh_accepted"

ssh_failed="$(render_ssh_log_report failed "" 10 < "$SAMPLE_SSH_LOG")"
assert_ok   "ssh log failed includes attacker IP" grep -q "198.51.100.77" <<< "$ssh_failed"
assert_fail "ssh log failed excludes accepted IP" grep -q "203.0.113.10" <<< "$ssh_failed"

ssh_filter="$(render_ssh_log_report filter "leo" 10 < "$SAMPLE_SSH_LOG")"
assert_ok   "ssh log filter matches user leo" grep -q "203.0.113.20" <<< "$ssh_filter"
assert_fail "ssh log filter excludes non-matching root" grep -q "203.0.113.10" <<< "$ssh_filter"

echo
echo "=== 6. Alpine / BusyBox 兼容单元测试 ==="
# 模拟 Alpine BusyBox df 超长设备名折行输出
BUSYBOX_DF_WRAP="$(printf 'Filesystem                Size      Used Available Use%% Mounted on\n/dev/disk/by-uuid/1111-2222-3333-4444\n                         20.0G      1.2G     17.8G   6%% /\n' | parse_df_output)"
assert_eq "parse_df_output joins BusyBox wrapped line" \
  "/dev/disk/by-uuid/1111-2222-3333-4444 20.0G 1.2G 17.8G 6% /" \
  "$(awk '{print $1,$2,$3,$4,$5,$6}' <<< "$BUSYBOX_DF_WRAP")"

GNU_DF_SINGLE="$(printf 'Filesystem      Size  Used Avail Use%% Mounted on\n/dev/vda1        40G   12G   26G  32%% /\n' | parse_df_output)"
assert_eq "parse_df_output handles single-line df" \
  "/dev/vda1 40G 12G 26G 32% /" \
  "$(awk '{print $1,$2,$3,$4,$5,$6}' <<< "$GNU_DF_SINGLE")"

# 模拟 /proc/meminfo 格式化（替代 BusyBox 不支持的 free -h）
MEMINFO_TMP="${TMP_DIR}/meminfo"
cat > "$MEMINFO_TMP" <<'MEMEOF'
MemTotal:        2097152 kB
MemFree:          524288 kB
MemAvailable:    1048576 kB
Buffers:          131072 kB
Cached:           393216 kB
SwapTotal:       1048576 kB
SwapFree:         786432 kB
MEMEOF
mem_tbl="$(format_meminfo_table "$MEMINFO_TMP")"
assert_ok "format_meminfo_table prints Mem 2.0Gi"  grep -q 'Mem:.*2\.0Gi' <<< "$mem_tbl"
assert_ok "format_meminfo_table prints Swap 1.0Gi" grep -q 'Swap:.*1\.0Gi' <<< "$mem_tbl"

# 模拟 Alpine /var/log/messages 格式的 sshd 日志
ALPINE_LOG="$(printf 'Dec  1 11:30:12 alpine auth.info sshd[456]: Accepted publickey for root from 203.0.113.5 port 55123 ssh2\n' | render_ssh_log_report accepted "" 5)"
assert_ok "render_ssh_log_report parses Alpine messages format" grep -q "203.0.113.5" <<< "$ALPINE_LOG"

echo
echo "=== 7. Cloudflare Tunnel 模块单元测试 ==="
SAMPLE_TOKEN="eyJhIjoiMTIzNDU2Nzg5MDEyMzQ1Njc4OTAiLCJ0IjoiYWJjZGVmZ2gtaWprbCIsInMiOiJ0ZXN0c2VjcmV0In0="
assert_eq "extract_cf_tunnel_token raw" "$SAMPLE_TOKEN" \
  "$(extract_cf_tunnel_token "$SAMPLE_TOKEN")"
assert_eq "extract_cf_tunnel_token from service install cmd" "$SAMPLE_TOKEN" \
  "$(extract_cf_tunnel_token "sudo cloudflared service install ${SAMPLE_TOKEN}")"
assert_eq "extract_cf_tunnel_token from --token cmd" "$SAMPLE_TOKEN" \
  "$(extract_cf_tunnel_token "cloudflared tunnel run --token ${SAMPLE_TOKEN}")"
assert_eq "extract_cf_tunnel_token from --token= quoted" "$SAMPLE_TOKEN" \
  "$(extract_cf_tunnel_token "cloudflared tunnel run --token='${SAMPLE_TOKEN}'")"
assert_fail "extract_cf_tunnel_token rejects short/invalid" extract_cf_tunnel_token "too-short"
assert_fail "extract_cf_tunnel_token rejects spaces" extract_cf_tunnel_token "invalid token with spaces"

tunnel_menu="$(printf '0\n' | OPS_USE_STDIN=1 bash "$OPS_SH" tunnel)"
assert_ok "tunnel CLI renders menu and exits on 0" grep -q "Cloudflare Tunnel" <<< "$tunnel_menu"
assert_ok "tunnel CLI shows API token auto-create option" grep -q "API 令牌一键创建/复用永久隧道" <<< "$tunnel_menu"
assert_fail "cf_pick_transport does not shadow caller proto/edge_ip" grep -q 'local p_choice i_choice proto=' "$OPS_SH"

# 验证默认隧道名与 JSON Token 解析（支持 POST 对象与 GET 字符串两种返回格式）
assert_ok "default_cf_tunnel_name returns non-empty" test -n "$(default_cf_tunnel_name)"
if command -v jq >/dev/null 2>&1; then
  assert_eq "parse_cf_tunnel_token_json object" "$SAMPLE_TOKEN" \
    "$(printf '{"success":true,"result":{"id":"tid-1","token":"%s"}}' "$SAMPLE_TOKEN" | parse_cf_tunnel_token_json)"
  assert_eq "parse_cf_tunnel_token_json string" "$SAMPLE_TOKEN" \
    "$(printf '{"success":true,"result":"%s"}' "$SAMPLE_TOKEN" | parse_cf_tunnel_token_json)"
  assert_eq "parse_cf_tunnel_token_json failed empty" "" \
    "$(printf '{"success":false,"errors":[{"message":"bad"}]}' | parse_cf_tunnel_token_json)"

  # 模拟完整 cf_api_provision_tunnel：创建新隧道（默认主机名）+ 复用同名隧道
  cf_api_mock_check="$(bash -c "
    set -euo pipefail
    OPS_SOURCE_ONLY=1 source '${OPS_SH}'
    TTY_FD=0
    eval \"\$(sed -n '/^  cf_api_provision_tunnel() {/,/^  }/p' '${OPS_SH}')\"
    cf_ensure_jq() { return 0; }
    default_cf_tunnel_name() { printf 'hk-edge-01'; }

    # 场景 A：新建隧道（直接回车采用默认主机名）
    cf_api_call() {
      case \"\$2 \$3\" in
        'GET /user/tokens/verify') printf '{\"success\":true,\"result\":{\"status\":\"active\"}}' ;;
        'GET /accounts?per_page=50') printf '{\"success\":true,\"result\":[{\"id\":\"0123456789abcdef0123456789abcdef\",\"name\":\"MainAcct\"}]}' ;;
        'GET /accounts/0123456789abcdef0123456789abcdef/cfd_tunnel?is_deleted=false&per_page=50') printf '{\"success\":true,\"result\":[]}' ;;
        'POST /accounts/0123456789abcdef0123456789abcdef/cfd_tunnel') printf '{\"success\":true,\"result\":{\"id\":\"uuid-new-1\",\"token\":\"${SAMPLE_TOKEN}\"}}' ;;
        *) return 1 ;;
      esac
    }
    token=''; tname=''; tid=''
    cf_api_provision_tunnel token tname tid <<< \$'fake-api-token\n\n' >/dev/null
    [[ \"\$token\" == '${SAMPLE_TOKEN}' && \"\$tname\" == 'hk-edge-01' && \"\$tid\" == 'uuid-new-1' ]]

    # 场景 B：同名隧道已存在 -> 回车确认复用并 GET /token
    cf_api_call() {
      case \"\$2 \$3\" in
        'GET /user/tokens/verify') printf '{\"success\":true,\"result\":{\"status\":\"active\"}}' ;;
        'GET /accounts?per_page=50') printf '{\"success\":true,\"result\":[{\"id\":\"0123456789abcdef0123456789abcdef\",\"name\":\"MainAcct\"}]}' ;;
        'GET /accounts/0123456789abcdef0123456789abcdef/cfd_tunnel?is_deleted=false&per_page=50') printf '{\"success\":true,\"result\":[{\"id\":\"uuid-exist-2\",\"name\":\"hk-edge-01\",\"status\":\"inactive\"}]}' ;;
        'GET /accounts/0123456789abcdef0123456789abcdef/cfd_tunnel/uuid-exist-2/token') printf '{\"success\":true,\"result\":\"${SAMPLE_TOKEN}\"}' ;;
        *) return 1 ;;
      esac
    }
    token=''; tname=''; tid=''
    cf_api_provision_tunnel token tname tid <<< \$'fake-api-token\n\ny\n' >/dev/null
    [[ \"\$token\" == '${SAMPLE_TOKEN}' && \"\$tname\" == 'hk-edge-01' && \"\$tid\" == 'uuid-exist-2' ]]
    echo OK
  ")"
  assert_eq "cf_api_provision_tunnel create & reuse mocked E2E" "OK" "$cf_api_mock_check"
fi

echo
echo "=== 8. 非 root 拦截与 errexit 隔离检查 ==="
if [[ "$(id -u)" -ne 0 ]]; then
  bbr_out="$(OPS_USE_STDIN=1 bash "$OPS_SH" bbr 2>&1 || true)"
  assert_ok   "non-root bbr shows root error" grep -q "需要 root 权限" <<< "$bbr_out"
  assert_fail "non-root bbr stops before body" grep -q "开启 TCP BBR" <<< "$bbr_out"
  ssh_out="$(OPS_USE_STDIN=1 bash "$OPS_SH" ssh 2>&1 || true)"
  assert_ok   "non-root ssh shows root error" grep -q "需要 root 权限" <<< "$ssh_out"
fi

echo
echo "=== 测试汇总: PASS=${PASS}, FAIL=${FAIL} ==="
(( FAIL == 0 ))
