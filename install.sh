#!/usr/bin/env bash
# =====================================================================
#  WaterWall Tunnel Manager
#  Server = Iran (ports are forwarded here)  |  Client = Foreign (Kharej)
#  Modes : Reverse (Kharej -> Iran)  |  Direct (Iran -> Kharej)
#  Proto : TCP (+ optional UDP)
#  Core  : https://github.com/radkesvat/WaterWall (latest release)
# =====================================================================

WW_DIR="${WW_DIR:-/etc/waterwall}"
SERVICE_NAME="waterwall"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
STATE_FILE="${WW_DIR}/tunnel.env"
REPO="radkesvat/WaterWall"
MAX_PORTS=400
# Pre-opened idle tunnel connections per port (Reverse mode). Higher = faster new connections.
MIN_UNUSED="${MIN_UNUSED:-64}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()  { echo -e "${CYAN}[i]${NC} $*"; }
ok()    { echo -e "${GREEN}[✓]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
err()   { echo -e "${RED}[✗]${NC} $*" >&2; }
pause() { echo; read -rp "Press Enter to continue..." _; }

# ---------------------------------------------------------------------
#  Helpers
# ---------------------------------------------------------------------
require_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Run this script as root (sudo bash $0)"
    exit 1
  fi
}

install_deps() {
  local missing=()
  for c in curl unzip jq; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  [[ ${#missing[@]} -eq 0 ]] && return 0
  info "Installing dependencies: ${missing[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y >/dev/null 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" >/dev/null 2>&1
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y "${missing[@]}" >/dev/null 2>&1
  elif command -v yum >/dev/null 2>&1; then
    yum install -y "${missing[@]}" >/dev/null 2>&1
  fi
  for c in "${missing[@]}"; do
    command -v "$c" >/dev/null 2>&1 || { err "Could not install '$c'. Install it manually."; return 1; }
  done
}

valid_ip() {
  local ip=$1
  if [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    for o in "${BASH_REMATCH[@]:1}"; do (( o <= 255 )) || return 1; done
    return 0
  fi
  [[ $ip =~ ^[0-9a-fA-F:]+$ && $ip == *:* ]]   # basic IPv6 check
}

valid_port() { [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }

# Parses "443,8080, 2053" into global array PORTS (unique, validated)
parse_ports() {
  local raw=$1 p
  PORTS=()
  raw=${raw// /}
  [[ -z $raw ]] && return 1
  IFS=',' read -ra parts <<< "$raw"
  for p in "${parts[@]}"; do
    [[ -z $p ]] && continue
    valid_port "$p" || { err "Invalid port: $p"; return 1; }
    [[ " ${PORTS[*]} " == *" $p "* ]] || PORTS+=("$p")
  done
  [[ ${#PORTS[@]} -eq 0 ]] && return 1
  (( ${#PORTS[@]} <= MAX_PORTS )) || { err "Maximum $MAX_PORTS ports."; return 1; }
}

port_in_use() {
  local proto=$1 port=$2
  if [[ $proto == tcp ]]; then
    ss -Hltn "sport = :$port" 2>/dev/null | grep -q .
  else
    ss -Hlun "sport = :$port" 2>/dev/null | grep -q .
  fi
}

ask() {   # ask "prompt" default -> REPLY
  local prompt=$1 def=$2
  if [[ -n $def ]]; then read -rp "$prompt [$def]: " REPLY; REPLY=${REPLY:-$def}
  else read -rp "$prompt: " REPLY; fi
}

ask_yn() { # ask_yn "prompt" y|n
  local def=$2 r
  read -rp "$1 [$( [[ $def == y ]] && echo Y/n || echo y/N )]: " r
  r=${r:-$def}
  [[ $r =~ ^[Yy] ]]
}

# ---------------------------------------------------------------------
#  Core download (latest release)
# ---------------------------------------------------------------------
pick_asset_candidates() {
  local arch; arch=$(uname -m)
  local has_avx2=0
  grep -qw avx2 /proc/cpuinfo 2>/dev/null && has_avx2=1
  case "$arch" in
    x86_64|amd64)
      if (( has_avx2 )); then
        echo "Waterwall-linux-clang-x64.zip Waterwall-linux-gcc-x64.zip Waterwall-linux-gcc-x64-old-cpu.zip"
      else
        echo "Waterwall-linux-gcc-x64-old-cpu.zip Waterwall-linux-clang-x64-old-cpu.zip Waterwall-linux-gcc-x64.zip"
      fi ;;
    aarch64|arm64)
      echo "Waterwall-linux-gcc-arm64.zip Waterwall-linux-clang-arm64.zip Waterwall-linux-gcc-arm64-old-cpu.zip" ;;
    *) echo "" ;;
  esac
}

download_core() {
  local tmp url="" tag="" json cand
  tmp=$(mktemp -d)
  mkdir -p "$WW_DIR"

  if ask_yn "Do you already have the WaterWall zip file on this server (offline install)?" n; then
    ask "Full path of the zip file" ""
    [[ -f $REPLY ]] || { err "File not found: $REPLY"; rm -rf "$tmp"; return 1; }
    cp "$REPLY" "$tmp/ww.zip"
    tag="manual"
  else
    info "Fetching latest release info from GitHub..."
    json=$(curl -fsSL --max-time 25 "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null)
    if [[ -n $json ]]; then
      tag=$(jq -r '.tag_name // empty' <<< "$json")
      for cand in $(pick_asset_candidates); do
        url=$(jq -r --arg n "$cand" '.assets[]? | select(.name==$n) | .browser_download_url' <<< "$json" | head -n1)
        [[ -n $url ]] && break
      done
    fi
    if [[ -z $url ]]; then
      cand=$(pick_asset_candidates | awk '{print $1}')
      [[ -z $cand ]] && { err "Unsupported CPU architecture: $(uname -m)"; rm -rf "$tmp"; return 1; }
      warn "GitHub API unavailable, falling back to: releases/latest/download/$cand"
      url="https://github.com/${REPO}/releases/latest/download/${cand}"
    fi
    info "Version: ${tag:-latest}"
    info "Downloading: $url"
    if ! curl -fL --retry 3 --max-time 300 -o "$tmp/ww.zip" "$url"; then
      err "Download failed. If GitHub is filtered on this server, download the zip"
      err "on another machine, upload it here and choose the offline option."
      rm -rf "$tmp"; return 1
    fi
  fi

  unzip -oq "$tmp/ww.zip" -d "$tmp/x" || { err "Invalid zip file."; rm -rf "$tmp"; return 1; }
  local bin
  bin=$(find "$tmp/x" -type f -iname 'Waterwall*' ! -iname '*.zip' | head -n1)
  [[ -z $bin ]] && { err "WaterWall binary not found in zip."; rm -rf "$tmp"; return 1; }
  install -m 755 "$bin" "$WW_DIR/Waterwall"
  # copy bundled libs (if any)
  [[ -d "$(dirname "$bin")/libs" ]] && cp -r "$(dirname "$bin")/libs" "$WW_DIR/" 2>/dev/null
  mkdir -p "$WW_DIR/libs" "$WW_DIR/log"
  echo "${tag:-unknown}" > "$WW_DIR/VERSION"
  rm -rf "$tmp"
  ok "WaterWall core installed: $WW_DIR/Waterwall (${tag:-unknown})"
}

# ---------------------------------------------------------------------
#  Config generation
#  Each forwarded port gets its own config file and its own tunnel port:
#    TCP tunnel of port #i      = BASE + i
#    UDP tunnel of port #i      = BASE + i (UDP socket) in Direct mode
#                               = BASE + 500 + i (TCP, UDP-over-TCP) in Reverse mode
# ---------------------------------------------------------------------
write_core_json() {
  local files=("$@") list="" f
  for f in "${files[@]}"; do list+="\"$f\","; done
  list=${list%,}
  cat > "$WW_DIR/core.json" <<EOF
{
  "log": {
    "path": "log/",
    "core":    { "loglevel": "INFO",  "file": "core.log",    "console": true },
    "network": { "loglevel": "ERROR", "file": "network.log", "console": false },
    "dns":     { "loglevel": "ERROR", "file": "dns.log",     "console": false }
  },
  "dns": {},
  "misc": {
    "workers": 0,
    "ram-profile": "server",
    "libs-path": "libs/"
  },
  "configs": [ $list ]
}
EOF
}

# --- Reverse mode --------------------------------------------------------
cfg_rev_server_tcp() { # user_port tunnel_port peer_ip
  local p=$1 t=$2 peer=$3 wl=""
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"
  cat <<EOF
{
  "name": "iran_reverse_tcp_$p",
  "nodes": [
    { "name": "users_in", "type": "TcpListener",
      "settings": { "address": "0.0.0.0", "port": $p, "nodelay": true }, "next": "bridge2" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" } },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" } },
    { "name": "reverse_server", "type": "ReverseServer", "settings": {}, "next": "bridge1" },
    { "name": "kharej_in", "type": "TcpListener",
      "settings": { "address": "0.0.0.0", "port": $t, "nodelay": true$wl }, "next": "reverse_server" }
  ]
}
EOF
}

cfg_rev_client_tcp() { # user_port tunnel_port iran_ip
  local p=$1 t=$2 iran=$3
  cat <<EOF
{
  "name": "kharej_reverse_tcp_$p",
  "nodes": [
    { "name": "core_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $p } },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "core_out" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $MIN_UNUSED }, "next": "iran_out" },
    { "name": "iran_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$iran", "port": $t } }
  ]
}
EOF
}

cfg_rev_server_udp() { # user_port tunnel_port peer_ip
  local p=$1 t=$2 peer=$3 wl=""
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"
  cat <<EOF
{
  "name": "iran_reverse_udp_$p",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "0.0.0.0", "port": $p }, "next": "udp_over_tcp" },
    { "name": "udp_over_tcp", "type": "UdpOverTcpClient", "settings": {}, "next": "bridge2" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" } },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" } },
    { "name": "reverse_server", "type": "ReverseServer", "settings": {}, "next": "bridge1" },
    { "name": "kharej_in", "type": "TcpListener",
      "settings": { "address": "0.0.0.0", "port": $t, "nodelay": true$wl }, "next": "reverse_server" }
  ]
}
EOF
}

cfg_rev_client_udp() { # user_port tunnel_port iran_ip
  local p=$1 t=$2 iran=$3
  cat <<EOF
{
  "name": "kharej_reverse_udp_$p",
  "nodes": [
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $p } },
    { "name": "udp_over_tcp", "type": "UdpOverTcpServer", "settings": {}, "next": "core_out_udp" },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "udp_over_tcp" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $MIN_UNUSED }, "next": "iran_out" },
    { "name": "iran_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$iran", "port": $t } }
  ]
}
EOF
}

# --- Direct mode ---------------------------------------------------------
cfg_dir_server_tcp() { # user_port tunnel_port kharej_ip
  local p=$1 t=$2 kh=$3
  cat <<EOF
{
  "name": "iran_direct_tcp_$p",
  "nodes": [
    { "name": "users_in", "type": "TcpListener",
      "settings": { "address": "0.0.0.0", "port": $p, "nodelay": true }, "next": "kharej_out" },
    { "name": "kharej_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$kh", "port": $t } }
  ]
}
EOF
}

cfg_dir_client_tcp() { # user_port tunnel_port iran_ip(optional whitelist)
  local p=$1 t=$2 peer=$3 wl=""
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"
  cat <<EOF
{
  "name": "kharej_direct_tcp_$p",
  "nodes": [
    { "name": "iran_in", "type": "TcpListener",
      "settings": { "address": "0.0.0.0", "port": $t, "nodelay": true$wl }, "next": "core_out" },
    { "name": "core_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $p } }
  ]
}
EOF
}

cfg_dir_server_udp() {
  local p=$1 t=$2 kh=$3
  cat <<EOF
{
  "name": "iran_direct_udp_$p",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "0.0.0.0", "port": $p }, "next": "kharej_out_udp" },
    { "name": "kharej_out_udp", "type": "UdpConnector",
      "settings": { "address": "$kh", "port": $t } }
  ]
}
EOF
}

cfg_dir_client_udp() {
  local p=$1 t=$2 peer=$3 wl=""
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"
  cat <<EOF
{
  "name": "kharej_direct_udp_$p",
  "nodes": [
    { "name": "iran_in_udp", "type": "UdpListener",
      "settings": { "address": "0.0.0.0", "port": $t$wl }, "next": "core_out_udp" },
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $p } }
  ]
}
EOF
}

cidr_of() { [[ $1 == *:* ]] && echo "$1/128" || echo "$1/32"; }

# generate_configs ROLE MODE UDP BASE PEER_IP  (uses global PORTS)
generate_configs() {
  local role=$1 mode=$2 udp=$3 base=$4 peer=$5
  local i=0 p t files=() f
  rm -f "$WW_DIR"/config_*.json
  for p in "${PORTS[@]}"; do
    i=$((i + 1))
    t=$((base + i))
    f="config_tcp_$p.json"
    case "$role-$mode" in
      server-reverse) cfg_rev_server_tcp "$p" "$t" "$peer" ;;
      client-reverse) cfg_rev_client_tcp "$p" "$t" "$peer" ;;
      server-direct)  cfg_dir_server_tcp "$p" "$t" "$peer" ;;
      client-direct)  cfg_dir_client_tcp "$p" "$t" "$peer" ;;
    esac > "$WW_DIR/$f"
    files+=("$f")

    if [[ $udp == 1 ]]; then
      f="config_udp_$p.json"
      case "$role-$mode" in
        server-reverse) cfg_rev_server_udp "$p" "$((base + 500 + i))" "$peer" ;;
        client-reverse) cfg_rev_client_udp "$p" "$((base + 500 + i))" "$peer" ;;
        server-direct)  cfg_dir_server_udp "$p" "$t" "$peer" ;;
        client-direct)  cfg_dir_client_udp "$p" "$t" "$peer" ;;
      esac > "$WW_DIR/$f"
      files+=("$f")
    fi
  done
  write_core_json "${files[@]}"
}

# ---------------------------------------------------------------------
#  systemd + firewall
# ---------------------------------------------------------------------
create_service() {
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=WaterWall Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$WW_DIR
ExecStart=$WW_DIR/Waterwall
Restart=always
RestartSec=3
LimitNOFILE=1048576
Nice=-10
IOSchedulingClass=best-effort
IOSchedulingPriority=0

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
  systemctl restart "$SERVICE_NAME"
}

open_firewall() { # proto port...
  local proto=$1; shift
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    for p in "$@"; do ufw allow "$p/$proto" >/dev/null 2>&1; done
    info "ufw: opened $proto ports: $*"
  fi
}

tune_sysctl() {
  # Load BBR now and on every boot (without the module the sysctl is silently ignored)
  modprobe tcp_bbr 2>/dev/null
  echo tcp_bbr > /etc/modules-load.d/waterwall-bbr.conf
  cat > /etc/sysctl.d/99-waterwall.conf <<'EOF'
# ---- WaterWall speed tuning ----
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
# big buffers for high-latency Iran <-> Kharej links
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.tcp_rmem = 4096 1048576 67108864
net.ipv4.tcp_wmem = 4096 1048576 67108864
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.core.netdev_max_backlog = 65536
# fixes stalls caused by broken PMTU / MTU black holes on the route
net.ipv4.tcp_mtu_probing = 1
# do not drop speed after short idle periods
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
# many concurrent connections
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.ip_local_port_range = 10240 65000
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
fs.file-max = 2097152
EOF
  sysctl --system >/dev/null 2>&1 || true
  if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) == bbr ]]; then
    ok "Speed tuning applied (BBR active)."
  else
    warn "Speed tuning applied, but BBR is not supported by this kernel."
  fi
}

# Re-apply tuning and regenerate configs of an existing tunnel (no re-entering values)
optimize_existing() {
  clear; echo -e "${BOLD}=== Optimize Existing Tunnel ===${NC}"
  if [[ ! -f $STATE_FILE ]]; then
    warn "No tunnel installed."
    return
  fi
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  parse_ports "$PORTS" || { err "Saved ports are invalid."; return; }
  generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER"
  tune_sysctl
  create_service
  sleep 2
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "Tunnel restarted with optimized settings."
  else
    err "Service did not start -> journalctl -u $SERVICE_NAME -n 50"
  fi
  [[ $MODE == direct ]] && warn "Direct mode opens a new Iran->Kharej handshake per user connection. Reverse mode is faster for browsing."
  info "Run this option on BOTH servers."
}

# ---------------------------------------------------------------------
#  Install flow
# ---------------------------------------------------------------------
choose_mode() {
  echo
  echo -e "${BOLD}Tunnel mode:${NC}"
  echo "  1) Reverse  (Kharej connects to Iran)  [recommended]"
  echo "  2) Direct   (Iran connects to Kharej)"
  local c; read -rp "Select [1]: " c
  case "${c:-1}" in
    2) MODE=direct ;;
    *) MODE=reverse ;;
  esac
}

read_ports() {
  while true; do
    ask "Ports to forward, comma separated (e.g. 443,8080,2053)" ""
    parse_ports "$REPLY" && break
    err "Please enter valid ports separated by commas."
  done
}

read_base_port() {
  local n=${#PORTS[@]} max_needed extra=0
  [[ $UDP == 1 && $MODE == reverse ]] && extra=500
  while true; do
    ask "Tunnel base port (port #i uses BASE+i)" "${1:-20000}"
    if valid_port "$REPLY"; then
      max_needed=$((REPLY + n + extra))
      if (( max_needed <= 65535 )); then BASE=$REPLY; break; fi
    fi
    err "Invalid base port (BASE + ports count + 500 must be <= 65535)."
  done
}

read_ip() { # prompt allow_empty
  while true; do
    ask "$1" ""
    [[ -z $REPLY && $2 == 1 ]] && break
    valid_ip "$REPLY" && break
    err "Invalid IP address."
  done
  PEER=$REPLY
}

tunnel_ports_list() { # print tunnel ports for summary
  local i=0 out=() p
  for p in "${PORTS[@]}"; do i=$((i+1)); out+=("$((BASE+i))"); done
  echo "${out[*]}"
}

save_state() {
  cat > "$STATE_FILE" <<EOF
ROLE=$1
MODE=$MODE
UDP=$UDP
BASE=$BASE
PEER=$PEER
PORTS=$(IFS=,; echo "${PORTS[*]}")
INSTALLED=$(date '+%F %T')
EOF
}

already_installed_check() {
  if [[ -f $STATE_FILE ]]; then
    warn "A tunnel is already installed on this server."
    ask_yn "Overwrite it with a new configuration?" n || return 1
    systemctl stop "$SERVICE_NAME" 2>/dev/null
  fi
  return 0
}

install_common_core() {
  install_deps || return 1
  if [[ -x $WW_DIR/Waterwall ]] && ! ask_yn "Core already exists ($(cat "$WW_DIR/VERSION" 2>/dev/null)). Re-download latest?" n; then
    return 0
  fi
  download_core
}

install_server() {
  clear; echo -e "${BOLD}=== Install SERVER (Iran) ===${NC}"
  already_installed_check || return
  choose_mode
  read_ports
  UDP=0; ask_yn "Forward UDP on these ports too?" y && UDP=1
  read_base_port 20000

  if [[ $MODE == reverse ]]; then
    read_ip "Kharej server IP (for whitelist, empty = allow all)" 1
  else
    read_ip "Kharej server IP" 0
  fi

  local p busy=0
  for p in "${PORTS[@]}"; do
    port_in_use tcp "$p" && { warn "TCP port $p is already in use on this server."; busy=1; }
    [[ $UDP == 1 ]] && port_in_use udp "$p" && { warn "UDP port $p is already in use on this server."; busy=1; }
  done
  (( busy )) && ! ask_yn "Continue anyway?" n && return

  install_common_core || return
  generate_configs server "$MODE" "$UDP" "$BASE" "$PEER"
  save_state server
  tune_sysctl
  open_firewall tcp "${PORTS[@]}"
  [[ $UDP == 1 ]] && open_firewall udp "${PORTS[@]}"
  if [[ $MODE == reverse ]]; then
    # shellcheck disable=SC2046
    open_firewall tcp $(tunnel_ports_list)
    [[ $UDP == 1 ]] && open_firewall tcp $(i=0; for p in "${PORTS[@]}"; do i=$((i+1)); echo $((BASE+500+i)); done)
  fi
  create_service
  print_summary server
}

install_client() {
  clear; echo -e "${BOLD}=== Install CLIENT (Kharej) ===${NC}"
  already_installed_check || return
  choose_mode
  echo
  warn "Use EXACTLY the same mode, ports (same order), UDP option and base port as the Iran server."
  read_ports
  UDP=0; ask_yn "Forward UDP on these ports too?" y && UDP=1
  read_base_port 20000

  if [[ $MODE == reverse ]]; then
    read_ip "Iran server IP" 0
  else
    read_ip "Iran server IP (for whitelist, empty = allow all)" 1
  fi

  install_common_core || return
  generate_configs client "$MODE" "$UDP" "$BASE" "$PEER"
  save_state client
  tune_sysctl
  if [[ $MODE == direct ]]; then
    # shellcheck disable=SC2046
    open_firewall tcp $(tunnel_ports_list)
    # shellcheck disable=SC2046
    [[ $UDP == 1 ]] && open_firewall udp $(tunnel_ports_list)
  fi
  create_service
  print_summary client
}

print_summary() {
  local role=$1
  sleep 2
  echo
  echo -e "${BOLD}================ Summary ================${NC}"
  echo -e " Role         : ${GREEN}$role$( [[ $role == server ]] && echo ' (Iran)' || echo ' (Kharej)')${NC}"
  echo -e " Mode         : $MODE"
  echo -e " Ports        : $(IFS=,; echo "${PORTS[*]}")"
  echo -e " UDP          : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo -e " Base port    : $BASE  (tunnel ports: $(tunnel_ports_list))"
  [[ $UDP == 1 && $MODE == reverse ]] && echo -e " UDP tunnels  : BASE+500+i (TCP)"
  echo -e " Peer IP      : ${PEER:-any}"
  echo -e " Core version : $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo -e " Service      : ${GREEN}running${NC}"
  else
    echo -e " Service      : ${RED}not running${NC}  -> journalctl -u $SERVICE_NAME -n 50"
  fi
  echo -e "${BOLD}=========================================${NC}"
  if [[ $role == server ]]; then
    info "Now run this script on the Kharej server and choose 'Install Client' with the same values."
    info "Users connect to this Iran server IP on ports: $(IFS=,; echo "${PORTS[*]}")"
  else
    info "Your service (e.g. Xray/V2Ray) must listen on 127.0.0.1 (or 0.0.0.0) on ports: $(IFS=,; echo "${PORTS[*]}")"
  fi
}

# ---------------------------------------------------------------------
#  Status
# ---------------------------------------------------------------------
show_status() {
  clear; echo -e "${BOLD}=== Tunnel Status ===${NC}"
  if [[ ! -f $STATE_FILE ]]; then
    warn "No tunnel installed."
    return
  fi
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  echo " Role      : $ROLE"
  echo " Mode      : $MODE"
  echo " Ports     : $PORTS"
  echo " UDP       : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo " Base port : $BASE"
  echo " Peer IP   : ${PEER:-any}"
  echo " Core      : $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  echo " Installed : $INSTALLED"
  echo
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo -e " Service   : ${GREEN}● running${NC} (since $(systemctl show -p ActiveEnterTimestamp --value "$SERVICE_NAME"))"
  else
    echo -e " Service   : ${RED}● stopped${NC}"
  fi
  echo
  echo -e "${BOLD}Listening sockets (Waterwall):${NC}"
  ss -tulnp 2>/dev/null | grep -i waterwall || echo "  none"
  echo
  echo -e "${BOLD}Established tunnel connections:${NC}"
  local cnt
  cnt=$(ss -tnp state established 2>/dev/null | grep -ci waterwall)
  echo "  $cnt"
  echo
  echo -e "${BOLD}Last log lines:${NC}"
  journalctl -u "$SERVICE_NAME" -n 15 --no-pager 2>/dev/null | tail -n 15
  echo
  echo "  r) Restart service   l) Live log   Enter) Back"
  local c; read -rp "> " c
  case $c in
    r|R) systemctl restart "$SERVICE_NAME" && ok "Restarted." ; sleep 1 ;;
    l|L) journalctl -u "$SERVICE_NAME" -f ;;
  esac
}

# ---------------------------------------------------------------------
#  Remove / Uninstall
# ---------------------------------------------------------------------
uninstall_tunnel() {
  clear; echo -e "${BOLD}=== Remove & Uninstall Tunnel ===${NC}"
  if [[ ! -d $WW_DIR && ! -f $SERVICE_FILE ]]; then
    warn "Nothing to remove."
    return
  fi
  ask_yn "This stops the tunnel and deletes $WW_DIR and the service. Continue?" n || return
  systemctl stop "$SERVICE_NAME" 2>/dev/null
  systemctl disable "$SERVICE_NAME" >/dev/null 2>&1
  rm -f "$SERVICE_FILE"
  systemctl daemon-reload
  rm -rf "$WW_DIR"
  rm -f /etc/sysctl.d/99-waterwall.conf /etc/modules-load.d/waterwall-bbr.conf
  ok "Tunnel removed and WaterWall uninstalled."
}

# ---------------------------------------------------------------------
#  Menu
# ---------------------------------------------------------------------
main_menu() {
  while true; do
    clear
    local st="${RED}not installed${NC}"
    if [[ -f $STATE_FILE ]]; then
      if systemctl is-active --quiet "$SERVICE_NAME"; then st="${GREEN}running${NC}"; else st="${YELLOW}stopped${NC}"; fi
    fi
    echo -e "${CYAN}╔══════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}${BOLD}        WaterWall Tunnel Manager          ${NC}${CYAN}║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════╝${NC}"
    echo -e "  Tunnel: $st"
    echo
    echo "  1) Install Server  (Iran)"
    echo "  2) Install Client  (Kharej)"
    echo "  3) Status"
    echo "  4) Remove & Uninstall Tunnel"
    echo "  5) Optimize Existing Tunnel (speed fix, no reinstall)"
    echo "  0) Exit"
    echo
    local c; read -rp "Select an option: " c
    case $c in
      1) install_server; pause ;;
      2) install_client; pause ;;
      3) show_status ;;
      4) uninstall_tunnel; pause ;;
      5) optimize_existing; pause ;;
      0) exit 0 ;;
      *) err "Invalid option"; sleep 1 ;;
    esac
  done
}

# Allow sourcing for tests without running the menu
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  require_root
  main_menu
fi
