#!/usr/bin/env bash
# =============================================================================
# relay-setup.sh — 跳板 VPS 一键部署（交互式向导）
#
# 部署内容：
#   1. nginx stream : TCP 443 按 SNI 分流（不解密，原样转发）
#                     - SNI = DERP 域名 -> 本机 derper
#                     - 其他 / 无 SNI   -> 上游 TCP（如 VLESS-Reality）
#   2. realm        : UDP 单端口转发（如 Hysteria2）
#   3. Tailscale    : 加入 Headscale / Tailscale，开启 Peer Relay
#   4. derper       : 自建 DERP，--verify-clients（只服务自己的 tailnet）
#   5. 内核         : BBR + fq
#   6. 自动连通性测试，并显示结果
#
# 用法（Debian 12/13、Ubuntu 22.04/24.04，root）：
#   bash <(curl -fsSL https://raw.githubusercontent.com/<用户>/<仓库>/main/relay-setup.sh)
#
# 脚本本身不含任何个人信息；所需信息在运行时逐项询问。
# 回答（不含密钥）保存在 /etc/relay-setup/answers.env，重跑时自动作为默认值。
# 也可用环境变量预填：HS_URL TS_HOSTNAME TS_TAGS RELAY_PORT DERP_HOST
#   DERP_LOCAL_PORT STUN_PORT UPSTREAM_TCP HY2_LISTEN_PORT HY2_UPSTREAM
#   NGINX_RESOLVERS TS_AUTHKEY
# =============================================================================
set -euo pipefail

SCRIPT_VERSION="1.0.0"
STATE_DIR="/etc/relay-setup"
ANSWERS="${STATE_DIR}/answers.env"
TITLE="跳板 VPS 部署向导 v${SCRIPT_VERSION}"

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# ----------------------------- 基础检查 -----------------------------
[[ $EUID -eq 0 ]] || die "请以 root 运行"
command -v apt-get >/dev/null || die "仅支持 Debian / Ubuntu"
# 通过 curl | bash 运行时 stdin 不是终端，向导需要从终端读取
if [[ ! -t 0 ]]; then
  if [[ -r /dev/tty ]]; then exec </dev/tty; else die "需要交互式终端"; fi
fi

case "$(uname -m)" in
  x86_64)  ARCH_REALM="x86_64";  ARCH_GO="amd64" ;;
  aarch64) ARCH_REALM="aarch64"; ARCH_GO="arm64" ;;
  *) die "不支持的架构：$(uname -m)" ;;
esac

export DEBIAN_FRONTEND=noninteractive
export NEWT_COLORS='root=,black window=,black border=white,black textbox=white,black button=black,white'

if ! command -v whiptail >/dev/null; then
  log "安装 whiptail（向导界面）"
  apt-get update -qq && apt-get install -y -qq whiptail >/dev/null
fi

# ----------------------------- 读取上次的回答 -----------------------------
mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
# 环境变量优先；未设置的项用上次的回答作为默认值
if [[ -f "$ANSWERS" ]]; then
  while IFS='=' read -r k v; do
    [[ "$k" =~ ^[A-Z0-9_]+$ ]] || continue
    [[ -z "${!k:-}" ]] && printf -v "$k" '%s' "${v//\'/}"
  done <"$ANSWERS"
fi

# ----------------------------- 向导工具函数 -----------------------------
H=12; W=74

cancelled() { clear; die "已取消"; }

# ask <变量名> <标题> <说明> <默认值> <校验函数>
ask() {
  local var="$1" title="$2" text="$3" def="$4" check="$5" val
  while true; do
    val=$(whiptail --title "$title" --inputbox "$text" $H $W "$def" 3>&1 1>&2 2>&3) || cancelled
    val="$(echo -n "$val" | xargs)"
    if "$check" "$val"; then printf -v "$var" '%s' "$val"; return; fi
    whiptail --title "输入有误" --msgbox "「${val}」格式不正确，请重新输入。" 8 $W
    def="$val"
  done
}

ask_secret() {
  local var="$1" title="$2" text="$3" val
  val=$(whiptail --title "$title" --passwordbox "$text" $H $W 3>&1 1>&2 2>&3) || cancelled
  printf -v "$var" '%s' "$(echo -n "$val" | xargs)"
}

is_port()     { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }
is_url()      { [[ "$1" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$ ]]; }
is_domain()   { [[ "$1" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]]; }
is_hostport() { [[ "$1" =~ ^[A-Za-z0-9.-]+:[0-9]+$ ]] && is_port "${1##*:}"; }
is_name()     { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; }
is_tags()     { [[ -z "$1" || "$1" =~ ^tag:[a-z0-9-]+(,tag:[a-z0-9-]+)*$ ]]; }
is_ips()      { [[ "$1" =~ ^[0-9a-fA-F.:\ ]+$ ]]; }
is_any()      { return 0; }

# ----------------------------- 向导 -----------------------------
whiptail --title "$TITLE" --yesno \
"本向导将在这台 VPS 上部署：

  • nginx：TCP 443 按 SNI 分流（DERP / 上游 TCP 原样转发）
  • realm：UDP 单端口转发（如 Hysteria2）
  • Tailscale：加入你的控制服务器，并开启 Peer Relay
  • derper：自建 DERP（仅服务你自己的 tailnet）
  • BBR，以及部署完成后的自动连通性测试

开始之前请确认：DERP 域名的 DNS A 记录已指向本机 IP。

继续？" 20 $W || cancelled

ask HS_URL "1/9 控制服务器" \
"Headscale（或 Tailscale）控制服务器地址：\n例：https://hs.example.com" \
"${HS_URL:-https://}" is_url

ask_secret TS_AUTHKEY "2/9 预授权密钥" \
"Pre-auth key（在 Headplane / headscale 中生成）。\n留空则稍后打印登录链接，由你手动批准。\n此项不会保存到磁盘。"

ask TS_HOSTNAME "3/9 节点名称" \
"本机在 tailnet 中的名称（小写字母、数字、连字符）：" \
"${TS_HOSTNAME:-relay-$(hostname -s | tr 'A-Z_' 'a-z-' | cut -c1-20)}" is_name

ask TS_TAGS "4/9 节点标签" \
"要通告的标签（逗号分隔，需在 ACL 的 tagOwners 中定义）。\nPeer Relay 授权通常按标签授予，例：tag:relay\n可留空。" \
"${TS_TAGS:-tag:relay}" is_tags

ask RELAY_PORT "5/9 Peer Relay 端口" \
"Tailscale Peer Relay 监听的 UDP 端口：" \
"${RELAY_PORT:-40000}" is_port

ask DERP_HOST "6/9 DERP 域名" \
"DERP 使用的域名（证书自动申请，需已解析到本机）：\n例：derp.example.com" \
"${DERP_HOST:-}" is_domain

ask UPSTREAM_TCP "7/9 上游 TCP" \
"443 端口上，非 DERP 流量转发到的上游（host:port），\n例：vless.example.com:443\n（VLESS-Reality 握手原样转发，本机不存任何密钥）" \
"${UPSTREAM_TCP:-}" is_hostport

ask HY2_UPSTREAM "8/9 上游 UDP" \
"UDP 转发的上游（host:port），通常是 Hysteria2 服务端实际监听端口\n（不是端口跳跃范围），例：hy2.example.com:12345" \
"${HY2_UPSTREAM:-}" is_hostport

ask HY2_LISTEN_PORT "9/9 本机 UDP 端口" \
"本机对外提供 UDP 转发的端口（客户端连接此端口）：" \
"${HY2_LISTEN_PORT:-20443}" is_port

# 高级选项
DERP_LOCAL_PORT="${DERP_LOCAL_PORT:-8443}"
STUN_PORT="${STUN_PORT:-3478}"
NGINX_RESOLVERS="${NGINX_RESOLVERS:-1.1.1.1 8.8.8.8}"
if whiptail --title "高级选项" --defaultno --yesno \
"高级选项（一般无需修改）：

  derper 本机端口 : ${DERP_LOCAL_PORT}（仅 127.0.0.1）
  STUN 端口       : ${STUN_PORT}/udp
  nginx 解析器    : ${NGINX_RESOLVERS}

是否修改？" 15 $W; then
  ask DERP_LOCAL_PORT "高级" "derper 本机监听端口（仅 127.0.0.1）：" "$DERP_LOCAL_PORT" is_port
  ask STUN_PORT "高级" "STUN UDP 端口：" "$STUN_PORT" is_port
  ask NGINX_RESOLVERS "高级" "nginx 解析上游域名用的 DNS（空格分隔）：" "$NGINX_RESOLVERS" is_ips
fi

# 端口冲突检查
for p in "$RELAY_PORT" "$STUN_PORT" "$HY2_LISTEN_PORT"; do
  n=0; for q in "$RELAY_PORT" "$STUN_PORT" "$HY2_LISTEN_PORT"; do [[ $p == "$q" ]] && n=$((n+1)); done
  (( n == 1 )) || die "UDP 端口重复：Relay=${RELAY_PORT} STUN=${STUN_PORT} 转发=${HY2_LISTEN_PORT}"
done

whiptail --title "确认" --yesno \
"控制服务器 : ${HS_URL}
预授权密钥 : $([[ -n $TS_AUTHKEY ]] && echo 已提供 || echo 未提供（稍后手动登录）)
节点名称   : ${TS_HOSTNAME}
节点标签   : ${TS_TAGS:-（无）}
Peer Relay : UDP ${RELAY_PORT}
DERP 域名  : ${DERP_HOST}
上游 TCP   : 443 -> ${UPSTREAM_TCP}
上游 UDP   : ${HY2_LISTEN_PORT} -> ${HY2_UPSTREAM}

开始部署？" 18 $W || cancelled
clear

# 保存回答（不含密钥）
umask 077
cat >"$ANSWERS" <<EOF
HS_URL='${HS_URL}'
TS_HOSTNAME='${TS_HOSTNAME}'
TS_TAGS='${TS_TAGS}'
RELAY_PORT='${RELAY_PORT}'
DERP_HOST='${DERP_HOST}'
DERP_LOCAL_PORT='${DERP_LOCAL_PORT}'
STUN_PORT='${STUN_PORT}'
UPSTREAM_TCP='${UPSTREAM_TCP}'
HY2_LISTEN_PORT='${HY2_LISTEN_PORT}'
HY2_UPSTREAM='${HY2_UPSTREAM}'
NGINX_RESOLVERS='${NGINX_RESOLVERS}'
EOF
umask 022

# ----------------------------- 软件包 -----------------------------
log "安装基础软件包"
apt-get update -qq
apt-get install -y -qq curl ca-certificates tar openssl iproute2 iputils-ping nginx >/dev/null
apt-get install -y -qq bind9-dnsutils >/dev/null 2>&1 || apt-get install -y -qq dnsutils >/dev/null
apt-get install -y -qq libnginx-mod-stream >/dev/null 2>&1 || true
nginx -V 2>&1 | grep -q -- '--with-stream' || ls /usr/lib/nginx/modules/ngx_stream_module.so >/dev/null 2>&1 \
  || die "nginx 缺少 stream 模块"

PUBLIC_IP="$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)"
DERP_IP="$(dig +short A "$DERP_HOST" @1.1.1.1 | tail -n1 || true)"
if [[ -n "$PUBLIC_IP" && "$DERP_IP" != "$PUBLIC_IP" ]]; then
  warn "${DERP_HOST} 解析为 '${DERP_IP:-空}'，本机公网 IP 为 ${PUBLIC_IP}；DNS 改好前证书无法签发"
fi

# ----------------------------- BBR -----------------------------
log "启用 BBR + fq"
cat >/etc/sysctl.d/90-relay-setup.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 7500000
net.core.wmem_max = 7500000
EOF
sysctl --system >/dev/null

# ----------------------------- Tailscale -----------------------------
log "安装 Tailscale"
command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh
systemctl enable --now tailscaled >/dev/null

if [[ "$(tailscale status --json 2>/dev/null | grep -o '"BackendState": *"[A-Za-z]*"' | grep -o '[A-Za-z]*"$' | tr -d '"')" != "Running" ]]; then
  UP_ARGS=(--login-server="$HS_URL" --hostname="$TS_HOSTNAME" --accept-dns=false)
  [[ -n "$TS_TAGS" ]] && UP_ARGS+=(--advertise-tags="$TS_TAGS")
  if [[ -n "$TS_AUTHKEY" ]]; then
    tailscale up "${UP_ARGS[@]}" --authkey="$TS_AUTHKEY"
  else
    warn "未提供预授权密钥：请打开下面的链接并在控制台批准本机，脚本会等待"
    tailscale up "${UP_ARGS[@]}"
  fi
fi
tailscale set --relay-server-port="$RELAY_PORT"
unset TS_AUTHKEY

# ----------------------------- derper -----------------------------
log "安装 Go 与 derper（首次约需 1–3 分钟）"
GO_VER="$(curl -fsS 'https://go.dev/VERSION?m=text' | head -n1)"
if [[ ! -x /usr/local/go/bin/go ]] || [[ "$(/usr/local/go/bin/go version | awk '{print $3}')" != "$GO_VER" ]]; then
  rm -rf /usr/local/go
  curl -fsSL "https://go.dev/dl/${GO_VER}.linux-${ARCH_GO}.tar.gz" | tar -C /usr/local -xz
fi
GOBIN=/usr/local/bin HOME=/root /usr/local/go/bin/go install tailscale.com/cmd/derper@latest

mkdir -p /var/lib/derper/certs
cat >/etc/systemd/system/derper.service <<EOF
[Unit]
Description=Tailscale DERP server (verify-clients)
After=network-online.target tailscaled.service
Wants=network-online.target
Requires=tailscaled.service

[Service]
ExecStart=/usr/local/bin/derper \\
  -hostname ${DERP_HOST} \\
  -a 127.0.0.1:${DERP_LOCAL_PORT} \\
  -certmode letsencrypt -certdir /var/lib/derper/certs \\
  -http-port -1 \\
  -stun -stun-port ${STUN_PORT} \\
  -verify-clients
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# ----------------------------- realm -----------------------------
log "安装 realm"
curl -fsSL "https://github.com/zhboner/realm/releases/latest/download/realm-${ARCH_REALM}-unknown-linux-musl.tar.gz" \
  | tar -xz -C /usr/local/bin realm
chmod +x /usr/local/bin/realm
mkdir -p /etc/realm
cat >/etc/realm/config.toml <<EOF
[log]
level = "warn"

[dns]
max_ttl = 300

[network]
no_tcp = true
use_udp = true

[[endpoints]]
listen = "0.0.0.0:${HY2_LISTEN_PORT}"
remote = "${HY2_UPSTREAM}"
EOF
cat >/etc/systemd/system/realm.service <<'EOF'
[Unit]
Description=realm UDP relay
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/realm -c /etc/realm/config.toml
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

# ----------------------------- nginx stream -----------------------------
log "配置 nginx（443 按 SNI 分流）"
rm -f /etc/nginx/sites-enabled/default
cat >/etc/nginx/stream-relay-setup.conf <<EOF
stream {
    resolver ${NGINX_RESOLVERS} valid=60s ipv6=off;
    resolver_timeout 5s;

    map \$ssl_preread_server_name \$relay_upstream {
        ${DERP_HOST}  127.0.0.1:${DERP_LOCAL_PORT};
        default       ${UPSTREAM_TCP};
    }

    server {
        listen 443;
        listen [::]:443;
        ssl_preread on;
        proxy_pass \$relay_upstream;
        proxy_connect_timeout 5s;
        proxy_timeout 1h;
    }
}
EOF
grep -q 'stream-relay-setup.conf' /etc/nginx/nginx.conf \
  || sed -i '/^http\s*{/i include /etc/nginx/stream-relay-setup.conf;\n' /etc/nginx/nginx.conf
nginx -t 2>/dev/null || { nginx -t; die "nginx 配置检查失败"; }

# ----------------------------- 启动 -----------------------------
log "启动服务"
systemctl daemon-reload
systemctl enable derper realm nginx >/dev/null
systemctl restart derper realm nginx

# ============================= 自动测试 =============================
log "运行连通性测试"
RESULTS=()
PASS=0; FAIL=0; INFO=0
ok()   { RESULTS+=("[通过] $*"); PASS=$((PASS+1)); }
bad()  { RESULTS+=("[失败] $*"); FAIL=$((FAIL+1)); }
note() { RESULTS+=("[提示] $*"); INFO=$((INFO+1)); }

# 1. 服务状态
for s in tailscaled derper realm nginx; do
  if systemctl is-active --quiet "$s"; then ok "服务 $s 运行中"; else bad "服务 $s 未运行（journalctl -u $s）"; fi
done

# 2. 端口监听
ss -ltn | grep -q ':443 '                         && ok "TCP 443 已监听（nginx）"            || bad "TCP 443 未监听"
ss -ltn | grep -q "127.0.0.1:${DERP_LOCAL_PORT} " && ok "derper 本机端口 ${DERP_LOCAL_PORT} 已监听" || bad "derper 未监听 ${DERP_LOCAL_PORT}"
ss -lun | grep -q ":${STUN_PORT} "                 && ok "STUN UDP ${STUN_PORT} 已监听"        || bad "STUN UDP ${STUN_PORT} 未监听"
ss -lun | grep -q ":${HY2_LISTEN_PORT} "           && ok "UDP 转发 ${HY2_LISTEN_PORT} 已监听"  || bad "UDP 转发 ${HY2_LISTEN_PORT} 未监听"
ss -lun | grep -q ":${RELAY_PORT} "                && ok "Peer Relay UDP ${RELAY_PORT} 已监听" || bad "Peer Relay UDP ${RELAY_PORT} 未监听"

# 3. Tailscale 状态
TS_STATE="$(tailscale status --json 2>/dev/null | grep -o '"BackendState": *"[A-Za-z]*"' | grep -o '[A-Za-z]*"$' | tr -d '"' || true)"
if [[ "$TS_STATE" == "Running" ]]; then
  ok "Tailscale 已连接，tailnet IP：$(tailscale ip -4 2>/dev/null | head -n1)"
  PEERS="$(tailscale status 2>/dev/null | grep -vc '^#' || true)"
  note "tailnet 中可见节点数：${PEERS}"
else
  bad "Tailscale 状态：${TS_STATE:-未知}"
fi

# 4. DERP：经 443 SNI 分流 + 证书（首次签发需一点时间，重试 90 秒）
DERP_CODE=""
for _ in $(seq 1 18); do
  DERP_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
               --resolve "${DERP_HOST}:443:127.0.0.1" "https://${DERP_HOST}/derp/probe" || true)"
  [[ "$DERP_CODE" =~ ^2 ]] && break
  sleep 5
done
if [[ "$DERP_CODE" =~ ^2 ]]; then
  ISSUER="$(echo | openssl s_client -connect 127.0.0.1:443 -servername "$DERP_HOST" 2>/dev/null \
            | openssl x509 -noout -issuer 2>/dev/null | sed 's/^issuer=//' || true)"
  ok "DERP 经 443 可达，证书有效（${ISSUER:-签发者未知}）"
else
  bad "DERP 经 443 不可达（HTTP ${DERP_CODE:-无响应}）：检查 DNS 是否指向本机、journalctl -u derper"
fi
if ps -o args= -C derper | grep -q -- '-verify-clients'; then
  ok "derper 已启用 --verify-clients"
else
  bad "derper 未启用 --verify-clients"
fi

# 5. 上游 TCP：经 nginx 用任意非 DERP SNI 握手（Reality 对未认证连接会回落到伪装站点）
UP_HOST="${UPSTREAM_TCP%:*}"; UP_PORT="${UPSTREAM_TCP##*:}"
T0=$(date +%s%N)
if timeout 6 bash -c "exec 3<>/dev/tcp/${UP_HOST}/${UP_PORT}" 2>/dev/null; then
  T1=$(date +%s%N); ok "上游 TCP ${UPSTREAM_TCP} 可连接，TCP 建连 $(( (T1-T0)/1000000 )) ms"
else
  bad "上游 TCP ${UPSTREAM_TCP} 无法连接"
fi
TLS_SUBJ="$(echo | timeout 8 openssl s_client -connect 127.0.0.1:443 -servername www.example.com 2>/dev/null \
            | openssl x509 -noout -subject 2>/dev/null | sed 's/^subject=//' || true)"
if [[ -n "$TLS_SUBJ" ]]; then
  ok "443 -> 上游 TLS 握手成功（对端证书：${TLS_SUBJ}）"
else
  note "443 -> 上游 TLS 握手无证书返回（Reality 对非伪装 SNI 可能直接断开，属正常；以客户端实测为准）"
fi

# 6. 上游 UDP：只能检查地址解析，UDP 转发需客户端实测
HY_HOST="${HY2_UPSTREAM%:*}"
HY_IP="$(getent ahostsv4 "$HY_HOST" | awk 'NR==1{print $1}' || true)"
if [[ -n "$HY_IP" ]]; then
  ok "上游 UDP ${HY2_UPSTREAM} 解析为 ${HY_IP}"
  RTT="$(ping -c 5 -q -W 2 "$HY_IP" 2>/dev/null | awk -F'/' '/^rtt/{print $5}' || true)"
  [[ -n "$RTT" ]] && note "到上游平均 RTT：${RTT} ms（ICMP）" || note "上游不响应 ICMP，跳过 RTT"
else
  bad "上游 UDP 主机 ${HY_HOST} 无法解析"
fi
note "UDP 转发（Hy2）需用客户端连接 ${PUBLIC_IP:-本机IP}:${HY2_LISTEN_PORT} 实测"

# 7. DERP 域名解析
if [[ -n "$PUBLIC_IP" && "$DERP_IP" == "$PUBLIC_IP" ]]; then
  ok "${DERP_HOST} 已解析到本机 ${PUBLIC_IP}"
else
  bad "${DERP_HOST} 解析为 '${DERP_IP:-空}'，本机为 ${PUBLIC_IP:-未知}"
fi

# ----------------------------- 结果展示 -----------------------------
REPORT="/root/relay-setup-report.txt"
{
  echo "部署时间：$(date '+%F %T %Z')    脚本版本：${SCRIPT_VERSION}"
  echo "结果：通过 ${PASS}  失败 ${FAIL}  提示 ${INFO}"
  echo
  printf '%s\n' "${RESULTS[@]}"
  echo
  echo "—— 需在 VPS 商家防火墙 / 安全组放行 ——"
  echo "  TCP 443                 上游 TCP 转发 + DERP"
  echo "  UDP ${STUN_PORT}                STUN"
  echo "  UDP ${RELAY_PORT}               Peer Relay"
  echo "  UDP ${HY2_LISTEN_PORT}               UDP 转发"
  echo
  echo "—— 客户端新增节点 ——"
  echo "  TCP 节点：server=${PUBLIC_IP:-<本机IP>} port=443，其余参数与原节点相同"
  echo "  UDP 节点：server=${PUBLIC_IP:-<本机IP>} port=${HY2_LISTEN_PORT}（单端口），其余参数与原节点相同"
  echo
  echo "—— 控制服务器侧（一次性）——"
  echo "  DERP map：hostname=${DERP_HOST} derpport=443 stunport=${STUN_PORT}"
  echo "  ACL：为 ${TS_TAGS:-本节点} 授予 tailscale.com/cap/relay"
} >"$REPORT"

whiptail --title "部署完成 — 通过 ${PASS} / 失败 ${FAIL}" --scrolltext --textbox "$REPORT" 30 90 || true
clear
cat "$REPORT"
echo
log "报告已保存：${REPORT}；重新运行本脚本可修改配置"
