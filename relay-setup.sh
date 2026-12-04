#!/usr/bin/env bash
# =============================================================================
# relay-setup.sh - One-shot relay VPS deployment (interactive wizard)
#
# Deploys:
#   1. nginx stream : TCP 443 split by SNI (no decryption, pass-through)
#                     - SNI = DERP hostname -> local derper
#                     - anything else      -> upstream TCP (e.g. VLESS-Reality)
#   2. realm        : single-port UDP forwarding (e.g. Hysteria2)
#                     + optional UDP port hopping (nftables redirect of a
#                       port range to the forward port)
#   3. Tailscale    : joins your control server, enables Peer Relay
#   4. derper       : self-hosted DERP with --verify-clients (cert via certbot)
#   5. Kernel       : BBR + fq
#   6. Post-deploy connectivity tests with a summary report
#
# Usage (Debian 12/13, Ubuntu 22.04/24.04, as root):
#   bash <(curl -fsSL https://raw.githubusercontent.com/<user>/<repo>/main/relay-setup.sh)
#
# The script contains no personal data; everything is asked at runtime.
# Answers (excluding the auth key) are saved to /etc/relay-setup/answers.env
# and reused as defaults on the next run.
# Environment variables can pre-fill answers: HS_URL TS_HOSTNAME TS_TAGS
#   RELAY_PORT DERP_HOST DERP_LOCAL_PORT STUN_PORT UPSTREAM_TCP
#   HY2_LISTEN_PORT HY2_UPSTREAM HY2_HOP_RANGE NGINX_RESOLVERS TS_AUTHKEY
# =============================================================================
set -euo pipefail

SCRIPT_VERSION="1.3.0"
STATE_DIR="/etc/relay-setup"
ANSWERS="${STATE_DIR}/answers.env"
TITLE="Relay VPS Setup v${SCRIPT_VERSION}"

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# ----------------------------- Pre-flight -----------------------------
[[ $EUID -eq 0 ]] || die "Please run as root"
command -v apt-get >/dev/null || die "Only Debian / Ubuntu are supported"
# When piped through curl | bash, stdin is not a terminal; read from the TTY
if [[ ! -t 0 ]]; then
  if [[ -r /dev/tty ]]; then exec </dev/tty; else die "An interactive terminal is required"; fi
fi

case "$(uname -m)" in
  x86_64)  ARCH_REALM="x86_64";  ARCH_GO="amd64" ;;
  aarch64) ARCH_REALM="aarch64"; ARCH_GO="arm64" ;;
  *) die "Unsupported architecture: $(uname -m)" ;;
esac

export DEBIAN_FRONTEND=noninteractive
export NEWT_COLORS='root=,black window=,black border=white,black textbox=white,black button=black,white'

if ! command -v whiptail >/dev/null; then
  log "Installing whiptail (wizard UI)"
  apt-get update -qq && apt-get install -y -qq whiptail >/dev/null
fi

# ----------------------------- Load previous answers -----------------------------
mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
# Environment variables win; previous answers fill in whatever is unset
if [[ -f "$ANSWERS" ]]; then
  while IFS='=' read -r k v; do
    [[ "$k" =~ ^[A-Z0-9_]+$ ]] || continue
    [[ -z "${!k:-}" ]] && printf -v "$k" '%s' "${v//\'/}"
  done <"$ANSWERS"
fi

# ----------------------------- Wizard helpers -----------------------------
H=12; W=74

cancelled() { clear; die "Cancelled"; }

# ask <var> <title> <prompt> <default> <validator>
ask() {
  local var="$1" title="$2" text="$3" def="$4" check="$5" val
  while true; do
    val=$(whiptail --title "$title" --inputbox "$text" $H $W "$def" 3>&1 1>&2 2>&3) || cancelled
    val="$(echo -n "$val" | xargs)"
    if "$check" "$val"; then printf -v "$var" '%s' "$val"; return; fi
    whiptail --title "Invalid input" --msgbox "\"${val}\" is not valid. Please try again." 8 $W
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
# Port range "start-end" (or "start:end"), start < end; empty = disabled
is_range()    {
  [[ -z "$1" ]] && return 0
  [[ "$1" =~ ^([0-9]+)[-:]([0-9]+)$ ]] || return 1
  local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"   # copy: is_port resets BASH_REMATCH
  is_port "$a" && is_port "$b" && (( 10#$a < 10#$b ))
}
in_range()    { [[ -n "$2" ]] && (( $1 >= ${2%-*} && $1 <= ${2#*-} )); }

# ----------------------------- Wizard -----------------------------
whiptail --title "$TITLE" --yesno \
"This wizard will deploy on this VPS:

  * nginx    : TCP 443 split by SNI (DERP / upstream TCP pass-through)
  * realm    : UDP forwarding (e.g. Hysteria2), optional port hopping
  * Tailscale: join your control server and enable Peer Relay
  * derper   : self-hosted DERP (serves only your own tailnet)
  * BBR, plus connectivity tests after deployment

Before you start: the DNS A record of your DERP hostname
must already point to this server's public IP.

Continue?" 20 $W || cancelled

ask HS_URL "1/10 Control server" \
"Headscale (or Tailscale) control server URL.\nExample: https://hs.example.com" \
"${HS_URL:-https://}" is_url

ask_secret TS_AUTHKEY "2/10 Pre-auth key" \
"Pre-auth key from Headplane / headscale.\nLeave empty to log in manually via a printed URL.\nThis value is never written to disk."

ask TS_HOSTNAME "3/10 Node name" \
"Name of this node in the tailnet\n(lowercase letters, digits, hyphens):" \
"${TS_HOSTNAME:-relay-$(hostname -s | tr 'A-Z_' 'a-z-' | cut -c1-20)}" is_name

ask TS_TAGS "4/10 Node tags" \
"Tags to advertise (comma-separated; must exist in ACL tagOwners).\nPeer Relay grants usually target a tag, e.g. tag:relay\nMay be left empty." \
"${TS_TAGS:-tag:relay}" is_tags

ask RELAY_PORT "5/10 Peer Relay port" \
"UDP port for Tailscale Peer Relay:" \
"${RELAY_PORT:-40000}" is_port

ask DERP_HOST "6/10 DERP hostname" \
"Hostname for DERP (certificate is issued automatically;\nmust already resolve to this server).\nExample: derp.example.com" \
"${DERP_HOST:-}" is_domain

ask UPSTREAM_TCP "7/10 Upstream TCP" \
"Where non-DERP traffic on port 443 is forwarded (host:port).\nExample: vless.example.com:443\n(Reality handshakes pass through untouched; no keys stored here)" \
"${UPSTREAM_TCP:-}" is_hostport

ask HY2_UPSTREAM "8/10 Upstream UDP" \
"UDP forwarding target (host:port), usually the Hysteria2 server's\nreal listening port (not the port-hopping range).\nExample: hy2.example.com:12345" \
"${HY2_UPSTREAM:-}" is_hostport

ask HY2_LISTEN_PORT "9/10 Local UDP port" \
"Public UDP port on this server that clients connect to:" \
"${HY2_LISTEN_PORT:-20443}" is_port

ask HY2_HOP_RANGE "10/10 UDP port hopping" \
"Optional port-hopping range for Hysteria2 clients, e.g. 46000-47999.\nAll UDP ports in the range are redirected to port ${HY2_LISTEN_PORT}.\nClients then use server_ports + hop_interval. Leave empty to disable." \
"${HY2_HOP_RANGE:-}" is_range
HY2_HOP_RANGE="${HY2_HOP_RANGE/:/-}"

# Advanced options
DERP_LOCAL_PORT="${DERP_LOCAL_PORT:-8443}"
STUN_PORT="${STUN_PORT:-3478}"
NGINX_RESOLVERS="${NGINX_RESOLVERS:-1.1.1.1 8.8.8.8}"
if whiptail --title "Advanced options" --defaultno --yesno \
"Advanced options (usually no change needed):

  derper local port : ${DERP_LOCAL_PORT} (127.0.0.1 only)
  STUN port         : ${STUN_PORT}/udp
  nginx resolvers   : ${NGINX_RESOLVERS}

Change them?" 15 $W; then
  ask DERP_LOCAL_PORT "Advanced" "derper local listen port (127.0.0.1 only):" "$DERP_LOCAL_PORT" is_port
  ask STUN_PORT "Advanced" "STUN UDP port:" "$STUN_PORT" is_port
  ask NGINX_RESOLVERS "Advanced" "DNS servers nginx uses to resolve upstreams (space-separated):" "$NGINX_RESOLVERS" is_ips
fi

# UDP port conflict check
for p in "$RELAY_PORT" "$STUN_PORT" "$HY2_LISTEN_PORT"; do
  n=0; for q in "$RELAY_PORT" "$STUN_PORT" "$HY2_LISTEN_PORT"; do [[ $p == "$q" ]] && n=$((n+1)); done
  (( n == 1 )) || die "Duplicate UDP ports: Relay=${RELAY_PORT} STUN=${STUN_PORT} Forward=${HY2_LISTEN_PORT}"
done
# The hopping range must not swallow other UDP services on this host
# (41641 is tailscaled's default direct-connection port)
for p in "$RELAY_PORT" "$STUN_PORT" 41641; do
  in_range "$p" "$HY2_HOP_RANGE" && die "UDP port ${p} lies inside the hopping range ${HY2_HOP_RANGE}; choose another range"
done

whiptail --title "Confirm" --yesno \
"Control server : ${HS_URL}
Pre-auth key   : $([[ -n $TS_AUTHKEY ]] && echo provided || echo 'not provided (manual login)')
Node name      : ${TS_HOSTNAME}
Node tags      : ${TS_TAGS:-(none)}
Peer Relay     : UDP ${RELAY_PORT}
DERP hostname  : ${DERP_HOST}
Upstream TCP   : 443 -> ${UPSTREAM_TCP}
Upstream UDP   : ${HY2_LISTEN_PORT} -> ${HY2_UPSTREAM}
Port hopping   : ${HY2_HOP_RANGE:-disabled}$([[ -n $HY2_HOP_RANGE ]] && echo " -> ${HY2_LISTEN_PORT}")

Start deployment?" 19 $W || cancelled
clear

# Save answers (without the auth key)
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
HY2_HOP_RANGE='${HY2_HOP_RANGE}'
NGINX_RESOLVERS='${NGINX_RESOLVERS}'
EOF
umask 022

# ----------------------------- Packages -----------------------------
log "Installing base packages"
apt-get update -qq
apt-get install -y -qq curl ca-certificates tar openssl iproute2 iputils-ping nginx >/dev/null
apt-get install -y -qq bind9-dnsutils >/dev/null 2>&1 || apt-get install -y -qq dnsutils >/dev/null
apt-get install -y -qq libnginx-mod-stream >/dev/null 2>&1 || true
nginx -V 2>&1 | grep -q -- '--with-stream' || ls /usr/lib/nginx/modules/ngx_stream_module.so >/dev/null 2>&1 \
  || die "nginx is missing the stream module"

PUBLIC_IP="$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)"
DERP_IP="$(dig +short A "$DERP_HOST" @1.1.1.1 | tail -n1 || true)"
if [[ -n "$PUBLIC_IP" && "$DERP_IP" != "$PUBLIC_IP" ]]; then
  warn "${DERP_HOST} resolves to '${DERP_IP:-nothing}', but this server is ${PUBLIC_IP}; the certificate cannot be issued until DNS is fixed"
fi

# ----------------------------- BBR -----------------------------
log "Enabling BBR + fq"
cat >/etc/sysctl.d/90-relay-setup.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 7500000
net.core.wmem_max = 7500000
EOF
sysctl --system >/dev/null

# ----------------------------- Tailscale -----------------------------
ts_state() {
  tailscale status --json 2>/dev/null | grep -o '"BackendState": *"[A-Za-z]*"' | grep -o '[A-Za-z]*"$' | tr -d '"' || true
}

log "Installing Tailscale"
command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh
systemctl enable --now tailscaled >/dev/null

if [[ "$(ts_state)" != "Running" ]]; then
  UP_ARGS=(--login-server="$HS_URL" --hostname="$TS_HOSTNAME" --accept-dns=false)
  [[ -n "$TS_TAGS" ]] && UP_ARGS+=(--advertise-tags="$TS_TAGS")
  if [[ -n "$TS_AUTHKEY" ]]; then
    tailscale up "${UP_ARGS[@]}" --authkey="$TS_AUTHKEY"
  else
    warn "No pre-auth key: open the URL below and approve this node; the script will wait"
    tailscale up "${UP_ARGS[@]}"
  fi
fi
tailscale set --relay-server-port="$RELAY_PORT"
unset TS_AUTHKEY

# ----------------------------- derper -----------------------------
log "Installing Go and derper (first run takes 1-3 minutes)"
GO_VER="$(curl -fsS 'https://go.dev/VERSION?m=text' | head -n1)"
if [[ ! -x /usr/local/go/bin/go ]] || [[ "$(/usr/local/go/bin/go version | awk '{print $3}')" != "$GO_VER" ]]; then
  rm -rf /usr/local/go
  curl -fsSL "https://go.dev/dl/${GO_VER}.linux-${ARCH_GO}.tar.gz" | tar -C /usr/local -xz
fi
GOBIN=/usr/local/bin HOME=/root /usr/local/go/bin/go install tailscale.com/cmd/derper@latest

# derper only serves TLS on a non-443 port in "manual" cert mode, so the
# certificate is obtained by certbot (HTTP-01 on port 80) and handed to derper.
log "Obtaining DERP certificate with certbot (HTTP-01, port 80)"
apt-get install -y -qq certbot >/dev/null
mkdir -p /var/lib/derper/certs /etc/letsencrypt/renewal-hooks/deploy
cat >/etc/letsencrypt/renewal-hooks/deploy/derper.sh <<EOF
#!/bin/sh
# Copy renewed certificate to derper's manual cert dir and restart derper
install -m 600 /etc/letsencrypt/live/${DERP_HOST}/fullchain.pem /var/lib/derper/certs/${DERP_HOST}.crt
install -m 600 /etc/letsencrypt/live/${DERP_HOST}/privkey.pem   /var/lib/derper/certs/${DERP_HOST}.key
systemctl restart derper 2>/dev/null || true
EOF
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/derper.sh
CERT_OK=0
if certbot certonly --standalone --non-interactive --agree-tos --register-unsafely-without-email \
     --keep-until-expiring -d "$DERP_HOST"; then
  RENEWED_LINEAGE="/etc/letsencrypt/live/${DERP_HOST}" /etc/letsencrypt/renewal-hooks/deploy/derper.sh
  CERT_OK=1
else
  warn "certbot failed: check that ${DERP_HOST} points here and TCP 80 is open in the provider firewall"
fi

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
  -certmode manual -certdir /var/lib/derper/certs \\
  -http-port -1 \\
  -stun -stun-port ${STUN_PORT} \\
  -verify-clients
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# ----------------------------- realm -----------------------------
log "Installing realm"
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

# ----------------------------- UDP port hopping -----------------------------
# Own nftables table, loaded by a oneshot unit. nftables.service is NOT enabled:
# its default config flushes the whole ruleset, including Tailscale's rules.
if [[ -n "$HY2_HOP_RANGE" ]]; then
  log "Configuring UDP port hopping ${HY2_HOP_RANGE} -> ${HY2_LISTEN_PORT}"
  command -v nft >/dev/null || apt-get install -y -qq nftables >/dev/null
  NFT_BIN="$(command -v nft)"
  cat >/etc/hy2-hop.nft <<EOF
table inet hy2hop
delete table inet hy2hop
table inet hy2hop {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    udp dport ${HY2_HOP_RANGE} redirect to :${HY2_LISTEN_PORT}
  }
}
EOF
  "$NFT_BIN" -c -f /etc/hy2-hop.nft || die "nftables rule check failed (/etc/hy2-hop.nft)"
  cat >/etc/systemd/system/hy2-hop.service <<EOF
[Unit]
Description=UDP port hopping (${HY2_HOP_RANGE} -> ${HY2_LISTEN_PORT})
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${NFT_BIN} -f /etc/hy2-hop.nft
ExecStop=${NFT_BIN} delete table inet hy2hop

[Install]
WantedBy=multi-user.target
EOF
elif [[ -f /etc/systemd/system/hy2-hop.service ]]; then
  log "Port hopping disabled: removing previous rules"
  systemctl disable --now hy2-hop >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/hy2-hop.service /etc/hy2-hop.nft
fi

# ----------------------------- nginx stream -----------------------------
log "Configuring nginx (SNI split on 443)"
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
nginx -t 2>/dev/null || { nginx -t; die "nginx configuration test failed"; }

# ----------------------------- Start -----------------------------
log "Starting services"
systemctl daemon-reload
systemctl enable derper realm nginx >/dev/null
systemctl restart derper realm nginx
if [[ -n "$HY2_HOP_RANGE" ]]; then
  systemctl enable hy2-hop >/dev/null
  systemctl restart hy2-hop
fi

# ============================= Tests =============================
log "Running connectivity tests"
RESULTS=()
PASS=0; FAIL=0; INFO=0
ok()   { RESULTS+=("[PASS] $*"); PASS=$((PASS+1)); }
bad()  { RESULTS+=("[FAIL] $*"); FAIL=$((FAIL+1)); }
note() { RESULTS+=("[INFO] $*"); INFO=$((INFO+1)); }

# 1. Services
for s in tailscaled derper realm nginx; do
  if systemctl is-active --quiet "$s"; then ok "Service $s is running"; else bad "Service $s is not running (journalctl -u $s)"; fi
done

# 2. Listening ports
ss -ltn | grep -q ':443 '                         && ok "TCP 443 listening (nginx)"                 || bad "TCP 443 not listening"
ss -ltn | grep -q "127.0.0.1:${DERP_LOCAL_PORT} " && ok "derper listening on 127.0.0.1:${DERP_LOCAL_PORT}" || bad "derper not listening on ${DERP_LOCAL_PORT}"
ss -lun | grep -q ":${STUN_PORT} "                 && ok "STUN UDP ${STUN_PORT} listening"            || bad "STUN UDP ${STUN_PORT} not listening"
ss -lun | grep -q ":${HY2_LISTEN_PORT} "           && ok "UDP forward ${HY2_LISTEN_PORT} listening"   || bad "UDP forward ${HY2_LISTEN_PORT} not listening"
ss -lun | grep -q ":${RELAY_PORT} "                && ok "Peer Relay UDP ${RELAY_PORT} listening"     || bad "Peer Relay UDP ${RELAY_PORT} not listening"

# 2b. Port hopping
if [[ -n "$HY2_HOP_RANGE" ]]; then
  if systemctl is-active --quiet hy2-hop \
     && nft list table inet hy2hop 2>/dev/null | grep -q "udp dport ${HY2_HOP_RANGE} redirect to :${HY2_LISTEN_PORT}"; then
    ok "Port hopping active: UDP ${HY2_HOP_RANGE} -> ${HY2_LISTEN_PORT}"
  else
    bad "Port hopping rule missing (systemctl status hy2-hop; nft list table inet hy2hop)"
  fi
  systemctl is-enabled --quiet hy2-hop && ok "Port hopping survives reboot (hy2-hop enabled)" \
                                       || bad "hy2-hop is not enabled at boot"
  systemctl is-enabled --quiet nftables 2>/dev/null \
    && note "nftables.service is enabled; its default config flushes all rules (incl. Tailscale's) at boot"
fi

# 3. Tailscale
TS_STATE="$(ts_state)"
if [[ "$TS_STATE" == "Running" ]]; then
  ok "Tailscale connected, tailnet IP: $(tailscale ip -4 2>/dev/null | head -n1)"
  PEERS="$(tailscale status 2>/dev/null | grep -vc '^#' || true)"
  note "Nodes visible in tailnet: ${PEERS}"
else
  bad "Tailscale state: ${TS_STATE:-unknown}"
fi

# 4. DERP via 443 SNI + certificate
if [[ "$CERT_OK" == 1 ]]; then ok "Certificate for ${DERP_HOST} obtained (certbot, auto-renew via certbot.timer)"
else bad "No certificate for ${DERP_HOST} (certbot failed; TCP 80 must be open, DNS must point here)"; fi
DERP_CODE=""
for _ in $(seq 1 6); do
  DERP_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
               --resolve "${DERP_HOST}:443:127.0.0.1" "https://${DERP_HOST}/derp/probe" || true)"
  [[ "$DERP_CODE" =~ ^2 ]] && break
  sleep 5
done
if [[ "$DERP_CODE" =~ ^2 ]]; then
  ISSUER="$(echo | openssl s_client -connect 127.0.0.1:443 -servername "$DERP_HOST" 2>/dev/null \
            | openssl x509 -noout -issuer 2>/dev/null | sed 's/^issuer=//' || true)"
  ok "DERP reachable via 443 with a valid certificate (${ISSUER:-issuer unknown})"
else
  bad "DERP not reachable via 443 (HTTP ${DERP_CODE:-no response}); check DNS and journalctl -u derper"
fi
if ps -o args= -C derper | grep -q -- '-verify-clients'; then
  ok "derper runs with --verify-clients"
else
  bad "derper is not running with --verify-clients"
fi

# 5. Upstream TCP
UP_HOST="${UPSTREAM_TCP%:*}"; UP_PORT="${UPSTREAM_TCP##*:}"
T0=$(date +%s%N)
if timeout 6 bash -c "exec 3<>/dev/tcp/${UP_HOST}/${UP_PORT}" 2>/dev/null; then
  T1=$(date +%s%N); ok "Upstream TCP ${UPSTREAM_TCP} reachable, connect time $(( (T1-T0)/1000000 )) ms"
else
  bad "Upstream TCP ${UPSTREAM_TCP} unreachable"
fi
TLS_SUBJ="$(echo | timeout 8 openssl s_client -connect 127.0.0.1:443 -servername www.example.com 2>/dev/null \
            | openssl x509 -noout -subject 2>/dev/null | sed 's/^subject=//' || true)"
if [[ -n "$TLS_SUBJ" ]]; then
  ok "443 -> upstream TLS handshake OK (peer certificate: ${TLS_SUBJ})"
else
  note "443 -> upstream returned no certificate (Reality may drop unknown SNIs; verify with a client)"
fi

# 6. Upstream UDP (only resolution/RTT can be checked here)
HY_HOST="${HY2_UPSTREAM%:*}"
HY_IP="$(getent ahostsv4 "$HY_HOST" | awk 'NR==1{print $1}' || true)"
if [[ -n "$HY_IP" ]]; then
  ok "Upstream UDP ${HY2_UPSTREAM} resolves to ${HY_IP}"
  RTT="$(ping -c 5 -q -W 2 "$HY_IP" 2>/dev/null | awk -F'/' '/^rtt/{print $5}' || true)"
  if [[ -n "$RTT" ]]; then note "Average RTT to upstream: ${RTT} ms (ICMP)"; else note "Upstream does not answer ICMP; RTT skipped"; fi
else
  bad "Upstream UDP host ${HY_HOST} does not resolve"
fi
note "UDP forwarding (Hy2) must be verified with a client at ${PUBLIC_IP:-<this IP>}:${HY2_LISTEN_PORT}"
[[ -n "$HY2_HOP_RANGE" ]] && note "Verify hopping: tcpdump -ni any 'udp dst portrange ${HY2_HOP_RANGE}' (destination port should change every hop_interval)"

# 7. DERP DNS
if [[ -n "$PUBLIC_IP" && "$DERP_IP" == "$PUBLIC_IP" ]]; then
  ok "${DERP_HOST} resolves to this server (${PUBLIC_IP})"
else
  bad "${DERP_HOST} resolves to '${DERP_IP:-nothing}', this server is ${PUBLIC_IP:-unknown}"
fi

# ----------------------------- Report -----------------------------
REPORT="/root/relay-setup-report.txt"
{
  echo "Deployed: $(date '+%F %T %Z')    Script version: ${SCRIPT_VERSION}"
  echo "Result: ${PASS} passed, ${FAIL} failed, ${INFO} info"
  echo
  printf '%s\n' "${RESULTS[@]}"
  echo
  echo "--- Open these in your provider's firewall / security group ---"
  echo "  TCP 443                 upstream TCP + DERP"
  echo "  TCP 80                  certificate issuance / renewal (certbot)"
  echo "  UDP ${STUN_PORT}                STUN"
  echo "  UDP ${RELAY_PORT}               Peer Relay"
  echo "  UDP ${HY2_LISTEN_PORT}               UDP forward"
  [[ -n "$HY2_HOP_RANGE" ]] && echo "  UDP ${HY2_HOP_RANGE}         port hopping"
  echo
  echo "--- New client nodes ---"
  echo "  TCP node: server=${PUBLIC_IP:-<this IP>} port=443, other settings same as the original node"
  if [[ -n "$HY2_HOP_RANGE" ]]; then
    echo "  UDP node: server=${PUBLIC_IP:-<this IP>} server_ports=[\"${HY2_HOP_RANGE/-/:}\"] hop_interval=30s"
    echo "            (or single port ${HY2_LISTEN_PORT}), other settings same as the original node"
  else
    echo "  UDP node: server=${PUBLIC_IP:-<this IP>} port=${HY2_LISTEN_PORT} (single port), other settings same as the original node"
  fi
  echo
  echo "--- Control server side (one-time) ---"
  echo "  DERP map: hostname=${DERP_HOST} derpport=443 stunport=${STUN_PORT}"
  echo "  ACL: grant tailscale.com/cap/relay to ${TS_TAGS:-this node}"
} >"$REPORT"

whiptail --title "Done - ${PASS} passed / ${FAIL} failed" --scrolltext --textbox "$REPORT" 30 100 || true
clear
cat "$REPORT"
echo
log "Report saved to ${REPORT}; re-run this script to change settings"
