#!/usr/bin/env bash
# =====================================================================
#  WaterWall Tunnel Manager  v2
#  Server = Iran (user ports are forwarded here) | Client = Kharej
#  Modes   : Reverse (Kharej -> Iran) | Direct (Iran -> Kharej)
#  Link    : IPv4 or IPv6 between the two servers
#  Proto   : TCP (+ optional UDP, carried over TCP)
#  Profiles: fast | gaming | speed | turbo
#  Watchdog: systemd timer, auto-restarts a broken tunnel
#  Core    : https://github.com/radkesvat/WaterWall (always latest)
# =====================================================================

WW_DIR="${WW_DIR:-/etc/waterwall}"
SERVICE_NAME="waterwall"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
WD_SERVICE="/etc/systemd/system/${SERVICE_NAME}-watchdog.service"
WD_TIMER="/etc/systemd/system/${SERVICE_NAME}-watchdog.timer"
STATE_FILE="${WW_DIR}/tunnel.env"
SYSCTL_FILE="/etc/sysctl.d/99-waterwall.conf"
REPO="radkesvat/WaterWall"
MAX_PORTS=300
UDP_OFFSET=500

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
  if [[ $EUID -ne 0 ]]; then err "Run as root: sudo bash $0"; exit 1; fi
}

install_deps() {
  local missing=() c
  for c in curl unzip jq; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  [[ ${#missing[@]} -eq 0 ]] && return 0
  info "Installing dependencies: ${missing[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y >/dev/null 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" >/dev/null 2>&1
  elif command -v dnf >/dev/null 2>&1; then dnf install -y "${missing[@]}" >/dev/null 2>&1
  elif command -v yum >/dev/null 2>&1; then yum install -y "${missing[@]}" >/dev/null 2>&1
  fi
  for c in "${missing[@]}"; do
    command -v "$c" >/dev/null 2>&1 || { err "Could not install '$c'."; return 1; }
  done
}

valid_ip4() {
  local o
  [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do (( 10#$o <= 255 )) || return 1; done
}
valid_ip6() {
  [[ $1 =~ ^[0-9a-fA-F:]+$ && $1 == *:*:* ]] || return 1
  local colons=${1//[^:]/}
  (( ${#colons} <= 7 ))
}
valid_port() { [[ $1 =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
cidr_of()    { [[ $1 == *:* ]] && echo "$1/128" || echo "$1/32"; }

# "443, 8080,2053" -> global array PORTS (unique, validated)
parse_ports() {
  local raw=${1// /} p parts
  PORTS=()
  [[ -z $raw ]] && return 1
  IFS=',' read -ra parts <<< "$raw"
  for p in "${parts[@]}"; do
    [[ -z $p ]] && continue
    valid_port "$p" || { err "Invalid port: $p"; return 1; }
    p=$((10#$p))
    [[ " ${PORTS[*]} " == *" $p "* ]] || PORTS+=("$p")
  done
  [[ ${#PORTS[@]} -gt 0 ]] || return 1
  (( ${#PORTS[@]} <= MAX_PORTS )) || { err "Maximum $MAX_PORTS ports."; return 1; }
}

port_in_use() { ss -Hl"${1:0:1}"n "sport = :$2" 2>/dev/null | grep -q .; }

ask() {
  local prompt=$1 def=$2
  if [[ -n $def ]]; then read -rp "$prompt [$def]: " REPLY; REPLY=${REPLY:-$def}
  else read -rp "$prompt: " REPLY; fi
}
ask_yn() {
  local def=$2 r
  read -rp "$1 [$( [[ $def == y ]] && echo Y/n || echo y/N )]: " r
  r=${r:-$def}
  [[ $r =~ ^[Yy] ]]
}

local_ips() {
  local v4 v6
  v4=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | paste -sd' ')
  v6=$(ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | paste -sd' ')
  echo -e " This server IPv4: ${v4:-none}"
  echo -e " This server IPv6: ${v6:-none}"
}

# ---------------------------------------------------------------------
#  Profiles
#    fast   : light & quick, low ping/jitter, small buffers
#    gaming : lowest latency/jitter, stable, busy-polling, fast failure detection
#    speed  : maximum throughput, big buffers, stable
#    turbo  : speed + low latency tricks, most aggressive (more CPU/RAM)
# ---------------------------------------------------------------------
profile_vars() {   # sets MIN_UNUSED NICE_LVL for $PROFILE
  case $PROFILE in
    fast)    MIN_UNUSED=32;  NICE_LVL=-5  ;;
    gaming)  MIN_UNUSED=64;  NICE_LVL=-15 ;;
    speed)   MIN_UNUSED=64;  NICE_LVL=-10 ;;
    turbo)   MIN_UNUSED=128; NICE_LVL=-15 ;;
    *)       PROFILE=default; MIN_UNUSED=16; NICE_LVL=0 ;;
  esac
}

choose_profile() {
  echo
  echo -e "${BOLD}Performance profile:${NC}"
  echo "  1) default - no profile, same as first script version (BBR only)  [default]"
  echo "  2) fast    - light & very fast connect, low ping and jitter"
  echo "  3) gaming  - lowest ping/jitter/latency, stable"
  echo "  4) speed   - maximum bandwidth, stable"
  echo "  5) turbo   - maximum bandwidth + low latency (more CPU/RAM)"
  local c; read -rp "Select [1]: " c
  case "${c:-1}" in
    2) PROFILE=fast ;; 3) PROFILE=gaming ;; 4) PROFILE=speed ;; 5) PROFILE=turbo ;;
    *) PROFILE=default ;;
  esac
  profile_vars
}

# default profile = exact values of the first script version
write_default_sysctl() {
  cat > "$SYSCTL_FILE" <<'EOF'
# ---- WaterWall tuning, profile: default ----
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_fastopen = 3
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
}

apply_sysctl() {
  local rmax rdef tcpr tcpw lowat backlog ka busy="" extra=""
  modprobe tcp_bbr 2>/dev/null
  echo tcp_bbr > /etc/modules-load.d/waterwall-bbr.conf 2>/dev/null

  if [[ $PROFILE == default ]]; then
    write_default_sysctl
    finish_sysctl
    return
  fi

  case $PROFILE in
    fast)
      rmax=16777216; rdef=262144
      tcpr="4096 262144 16777216"; tcpw="4096 262144 16777216"
      lowat=16384; backlog=16384; ka="120 15 4" ;;
    gaming)
      rmax=8388608; rdef=262144
      tcpr="4096 131072 8388608"; tcpw="4096 131072 8388608"
      lowat=16384; backlog=16384; ka="60 10 3"
      busy=$'net.core.busy_poll = 50\nnet.core.busy_read = 50'
      extra=$'net.ipv4.tcp_autocorking = 0\nnet.ipv4.tcp_retries2 = 8' ;;
    speed)
      rmax=67108864; rdef=1048576
      tcpr="4096 1048576 67108864"; tcpw="4096 1048576 67108864"
      lowat=131072; backlog=250000; ka="300 30 5" ;;
    turbo)
      rmax=134217728; rdef=2097152
      tcpr="4096 2097152 134217728"; tcpw="4096 2097152 134217728"
      lowat=65536; backlog=250000; ka="120 15 4"
      busy=$'net.core.busy_poll = 50\nnet.core.busy_read = 50'
      extra=$'net.ipv4.tcp_autocorking = 0' ;;
  esac
  read -r ka_t ka_i ka_p <<< "$ka"

  cat > "$SYSCTL_FILE" <<EOF
# ---- WaterWall tuning, profile: $PROFILE ----
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = $rmax
net.core.wmem_max = $rmax
net.core.rmem_default = $rdef
net.core.wmem_default = $rdef
net.ipv4.tcp_rmem = $tcpr
net.ipv4.tcp_wmem = $tcpw
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.ipv4.tcp_notsent_lowat = $lowat
net.core.netdev_max_backlog = $backlog
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_keepalive_time = $ka_t
net.ipv4.tcp_keepalive_intvl = $ka_i
net.ipv4.tcp_keepalive_probes = $ka_p
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.ip_local_port_range = 10240 65000
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
fs.file-max = 2097152
$busy
$extra
EOF
  finish_sysctl
}

finish_sysctl() {
  if [[ ${IPV6:-0} == 1 ]]; then
    printf 'net.ipv6.conf.all.disable_ipv6 = 0\nnet.ipv6.conf.default.disable_ipv6 = 0\n' >> "$SYSCTL_FILE"
  fi
  sysctl --system >/dev/null 2>&1 || true
  if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) == bbr ]]; then
    ok "Profile '$PROFILE' applied (BBR active)."
  else
    warn "Profile '$PROFILE' applied, but this kernel does not support BBR."
  fi
}

# ---------------------------------------------------------------------
#  Core download - always the latest release, always online
# ---------------------------------------------------------------------
asset_candidates() {
  local avx2=0
  grep -qw avx2 /proc/cpuinfo 2>/dev/null && avx2=1
  case "$(uname -m)" in
    x86_64|amd64)
      if (( avx2 )); then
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
  local tmp json tag="" url="" cand urls=() bin
  install_deps || return 1
  [[ -z $(asset_candidates) ]] && { err "Unsupported CPU: $(uname -m)"; return 1; }
  tmp=$(mktemp -d)
  mkdir -p "$WW_DIR/libs" "$WW_DIR/log"

  info "Getting latest WaterWall release from GitHub..."
  json=$(curl -fsSL --retry 3 --max-time 25 "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null)
  if [[ -n $json ]]; then
    tag=$(jq -r '.tag_name // empty' <<< "$json" 2>/dev/null)
    for cand in $(asset_candidates); do
      url=$(jq -r --arg n "$cand" '.assets[]? | select(.name==$n) | .browser_download_url' <<< "$json" 2>/dev/null | head -n1)
      [[ -n $url ]] && urls+=("$url")
    done
  fi
  # fallback: GitHub "latest" redirect links
  for cand in $(asset_candidates); do
    urls+=("https://github.com/${REPO}/releases/latest/download/${cand}")
  done

  for url in "${urls[@]}"; do
    info "Downloading ${tag:-latest}: ${url##*/}"
    if curl -fL --retry 3 --connect-timeout 15 --max-time 300 -o "$tmp/ww.zip" "$url" \
       && unzip -oq "$tmp/ww.zip" -d "$tmp/x" 2>/dev/null; then
      bin=$(find "$tmp/x" -type f -iname 'Waterwall*' ! -iname '*.zip' | head -n1)
      [[ -n $bin ]] && break
    fi
    rm -rf "$tmp/x" "$tmp/ww.zip"; bin=""
  done
  if [[ -z $bin ]]; then
    err "Download failed. Check that this server can reach github.com."
    rm -rf "$tmp"; return 1
  fi

  systemctl stop "$SERVICE_NAME" 2>/dev/null
  install -m 755 "$bin" "$WW_DIR/Waterwall"
  [[ -d "$(dirname "$bin")/libs" ]] && cp -r "$(dirname "$bin")/libs/." "$WW_DIR/libs/" 2>/dev/null
  echo "${tag:-latest}" > "$WW_DIR/VERSION"
  rm -rf "$tmp"
  ok "WaterWall core installed (${tag:-latest})"
}

# ---------------------------------------------------------------------
#  Config generation
#    TCP of port #i : tunnel port BASE+i
#    UDP of port #i : tunnel port BASE+500+i (UDP carried over TCP, both modes)
# ---------------------------------------------------------------------
n_tl() { printf '{ "name": "%s", "type": "TcpListener", "settings": { "address": "%s", "port": %s, "nodelay": true%s }, "next": "%s" }' "$1" "$2" "$3" "$4" "$5"; }
n_tc() { printf '{ "name": "%s", "type": "TcpConnector", "settings": { "nodelay": true, "address": "%s", "port": %s } }' "$1" "$2" "$3"; }
n_ul() { printf '{ "name": "%s", "type": "UdpListener", "settings": { "address": "%s", "port": %s }, "next": "%s" }' "$1" "$2" "$3" "$4"; }
n_uc() { printf '{ "name": "%s", "type": "UdpConnector", "settings": { "address": "%s", "port": %s } }' "$1" "$2" "$3"; }
n_x()  { # name type settings [next]
  if [[ -n $4 ]]; then printf '{ "name": "%s", "type": "%s", "settings": %s, "next": "%s" }' "$1" "$2" "$3" "$4"
  else printf '{ "name": "%s", "type": "%s", "settings": %s }' "$1" "$2" "$3"; fi
}
mk_cfg() { # name node...
  local name=$1 first=1 n; shift
  printf '{\n  "name": "%s",\n  "nodes": [\n    ' "$name"
  for n in "$@"; do (( first )) || printf ',\n    '; printf '%s' "$n"; first=0; done
  printf '\n  ]\n}\n'
}

write_core_json() {
  local list="" f nl="ERROR" nc="false"
  # default profile keeps the first version's log settings
  [[ $PROFILE == default ]] && { nl="WARN"; nc="true"; }
  for f in "$@"; do list+="\"$f\", "; done
  list=${list%, }
  cat > "$WW_DIR/core.json" <<EOF
{
  "log": {
    "path": "log/",
    "core":    { "loglevel": "INFO", "file": "core.log",    "console": true },
    "network": { "loglevel": "$nl", "file": "network.log", "console": $nc },
    "dns":     { "loglevel": "$nl", "file": "dns.log",     "console": $nc }
  },
  "dns": {},
  "misc": { "workers": 0, "ram-profile": "server", "libs-path": "libs/" },
  "configs": [ $list ]
}
EOF
}

# generate_configs  (uses globals ROLE MODE UDP BASE PEER IPV6 PORTS MIN_UNUSED)
generate_configs() {
  local i=0 p t tu files=() wl="" lst ru tcp_fw=() udp_fw=()
  lst=$([[ $IPV6 == 1 ]] && echo "::" || echo "0.0.0.0")
  [[ $MODE == reverse && $ROLE == server && -n $PEER ]] && wl=$(printf ', "whitelist": ["%s"]' "$(cidr_of "$PEER")")
  ru=$(printf '{ "minimum-unused": %s }' "$MIN_UNUSED")
  rm -f "$WW_DIR"/config_*.json

  for p in "${PORTS[@]}"; do
    i=$((i + 1)); t=$((BASE + i)); tu=$((BASE + UDP_OFFSET + i))

    case "$ROLE-$MODE" in
      server-reverse)
        mk_cfg "iran_rev_tcp_$p" \
          "$(n_tl users_in 0.0.0.0 "$p" "" bridge2)" \
          "$(n_x bridge2 Bridge '{ "pair": "bridge1" }')" \
          "$(n_x bridge1 Bridge '{ "pair": "bridge2" }')" \
          "$(n_x reverse_server ReverseServer '{}' bridge1)" \
          "$(n_tl kharej_in "$lst" "$t" "$wl" reverse_server)"
        tcp_fw+=("$p" "$t") ;;
      client-reverse)
        mk_cfg "kharej_rev_tcp_$p" \
          "$(n_tc core_out 127.0.0.1 "$p")" \
          "$(n_x bridge1 Bridge '{ "pair": "bridge2" }' core_out)" \
          "$(n_x bridge2 Bridge '{ "pair": "bridge1" }' reverse_client)" \
          "$(n_x reverse_client ReverseClient "$ru" iran_out)" \
          "$(n_tc iran_out "$PEER" "$t")" ;;
      server-direct)
        mk_cfg "iran_dir_tcp_$p" \
          "$(n_tl users_in 0.0.0.0 "$p" "" kharej_out)" \
          "$(n_tc kharej_out "$PEER" "$t")"
        tcp_fw+=("$p") ;;
      client-direct)
        mk_cfg "kharej_dir_tcp_$p" \
          "$(n_tl iran_in "$lst" "$t" "" core_out)" \
          "$(n_tc core_out 127.0.0.1 "$p")"
        tcp_fw+=("$t") ;;
    esac > "$WW_DIR/config_tcp_$p.json"
    files+=("config_tcp_$p.json")

    [[ $UDP == 1 ]] || continue
    case "$ROLE-$MODE" in
      server-reverse)
        mk_cfg "iran_rev_udp_$p" \
          "$(n_ul users_in_udp 0.0.0.0 "$p" udp_over_tcp)" \
          "$(n_x udp_over_tcp UdpOverTcpClient '{}' bridge2)" \
          "$(n_x bridge2 Bridge '{ "pair": "bridge1" }')" \
          "$(n_x bridge1 Bridge '{ "pair": "bridge2" }')" \
          "$(n_x reverse_server ReverseServer '{}' bridge1)" \
          "$(n_tl kharej_in "$lst" "$tu" "$wl" reverse_server)"
        udp_fw+=("$p"); tcp_fw+=("$tu") ;;
      client-reverse)
        mk_cfg "kharej_rev_udp_$p" \
          "$(n_uc core_out_udp 127.0.0.1 "$p")" \
          "$(n_x udp_over_tcp UdpOverTcpServer '{}' core_out_udp)" \
          "$(n_x bridge1 Bridge '{ "pair": "bridge2" }' udp_over_tcp)" \
          "$(n_x bridge2 Bridge '{ "pair": "bridge1" }' reverse_client)" \
          "$(n_x reverse_client ReverseClient "$ru" iran_out)" \
          "$(n_tc iran_out "$PEER" "$tu")" ;;
      server-direct)
        mk_cfg "iran_dir_udp_$p" \
          "$(n_ul users_in_udp 0.0.0.0 "$p" udp_over_tcp)" \
          "$(n_x udp_over_tcp UdpOverTcpClient '{}' kharej_out)" \
          "$(n_tc kharej_out "$PEER" "$tu")"
        udp_fw+=("$p") ;;
      client-direct)
        mk_cfg "kharej_dir_udp_$p" \
          "$(n_tl iran_in "$lst" "$tu" "" udp_over_tcp)" \
          "$(n_x udp_over_tcp UdpOverTcpServer '{}' core_out_udp)" \
          "$(n_uc core_out_udp 127.0.0.1 "$p")"
        tcp_fw+=("$tu") ;;
    esac > "$WW_DIR/config_udp_$p.json"
    files+=("config_udp_$p.json")
  done

  write_core_json "${files[@]}"
  FW_TCP=$(IFS=,; echo "${tcp_fw[*]}")
  FW_UDP=$(IFS=,; echo "${udp_fw[*]}")
}

# ---------------------------------------------------------------------
#  Firewall (ufw / firewalld / iptables), tagged "waterwall"
# ---------------------------------------------------------------------
fw_open() { # proto "p1,p2,..."
  local proto=$1 list=$2 p
  [[ -z $list ]] && return 0
  IFS=',' read -ra _ps <<< "$list"
  for p in "${_ps[@]}"; do
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
      ufw allow "$p/$proto" comment waterwall >/dev/null 2>&1
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
      firewall-cmd --permanent --add-port="$p/$proto" >/dev/null 2>&1
    fi
    for ipt in iptables ip6tables; do
      command -v $ipt >/dev/null 2>&1 || continue
      $ipt -C INPUT -p "$proto" --dport "$p" -m comment --comment waterwall -j ACCEPT 2>/dev/null ||
        $ipt -I INPUT -p "$proto" --dport "$p" -m comment --comment waterwall -j ACCEPT 2>/dev/null
    done
  done
  command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1
  info "Firewall: allowed $proto $list"
}

fw_cleanup() {
  local ipt rule
  for ipt in iptables ip6tables; do
    command -v $ipt >/dev/null 2>&1 || continue
    $ipt -S INPUT 2>/dev/null | grep -- '--comment waterwall' | sed 's/^-A /-D /' | while read -r rule; do
      # shellcheck disable=SC2086
      $ipt $rule 2>/dev/null
    done
  done
  if command -v ufw >/dev/null 2>&1; then
    ufw status numbered 2>/dev/null | grep -i waterwall | grep -o '^\[ *[0-9]*\]' | tr -d '[] ' | sort -rn |
      while read -r n; do ufw --force delete "$n" >/dev/null 2>&1; done
  fi
}

# ---------------------------------------------------------------------
#  systemd service + watchdog
# ---------------------------------------------------------------------
create_service() {
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=WaterWall Tunnel ($ROLE/$MODE/$PROFILE)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
WorkingDirectory=$WW_DIR
ExecStart=$WW_DIR/Waterwall
Restart=always
RestartSec=$( [[ $PROFILE == default ]] && echo 3 || echo 2 )
LimitNOFILE=1048576
$( [[ $NICE_LVL != 0 ]] && printf 'Nice=%s\nIOSchedulingClass=best-effort\nIOSchedulingPriority=0' "$NICE_LVL" )

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
  systemctl restart "$SERVICE_NAME"
}

install_watchdog() {
  cat > "$WW_DIR/watchdog.sh" <<'EOF'
#!/usr/bin/env bash
# WaterWall watchdog - runs every 30s from waterwall-watchdog.timer
WW_DIR=/etc/waterwall
source "$WW_DIR/tunnel.env" 2>/dev/null || exit 0
LOG="$WW_DIR/log/watchdog.log"
CNT=/run/waterwall-wd.fail
mkdir -p "$WW_DIR/log"
log() { echo "$(date '+%F %T') $*" >> "$LOG"; tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"; }
restart() { log "RESTART: $1"; systemctl restart waterwall; echo 0 > "$CNT"; exit 0; }

# 1) service must be running
systemctl is-active --quiet waterwall || restart "service was down"

# 2) expected listening ports must be open
IFS=',' read -ra P <<< "$PORTS"
listen=()
i=0
for p in "${P[@]}"; do
  i=$((i+1))
  case "$ROLE-$MODE" in
    server-reverse) listen+=("$p" "$((BASE+i))"); [[ $UDP == 1 ]] && listen+=("$((BASE+500+i))") ;;
    server-direct)  listen+=("$p") ;;
    client-direct)  listen+=("$((BASE+i))"); [[ $UDP == 1 ]] && listen+=("$((BASE+500+i))") ;;
  esac
done
for p in "${listen[@]}"; do
  ss -Hltn "sport = :$p" 2>/dev/null | grep -q . || restart "port $p not listening"
done

# 3) tunnel health towards the other server
pf=$PEER; [[ $PEER == *:* ]] && pf="[$PEER]"
healthy=1; limit=3
case "$ROLE-$MODE" in
  client-reverse)
    n=$(ss -Htn state established "dst $pf" 2>/dev/null | wc -l)
    (( n > 0 )) || healthy=0 ;;
  server-reverse)
    limit=6
    if [[ -n $PEER ]]; then
      n=$(ss -Htn state established "dst $pf" 2>/dev/null | wc -l)
      (( n > 0 )) || healthy=0
    fi ;;
  server-direct)
    timeout 4 bash -c "exec 3<>/dev/tcp/$PEER/$((BASE+1))" 2>/dev/null || healthy=0 ;;
esac

f=$(cat "$CNT" 2>/dev/null || echo 0)
if (( healthy )); then
  (( f > 0 )) && log "tunnel recovered"
  echo 0 > "$CNT"
else
  f=$((f+1)); echo "$f" > "$CNT"
  log "tunnel check failed ($f/$limit)"
  (( f >= limit )) && restart "tunnel to $PEER not healthy"
fi
exit 0
EOF
  chmod 755 "$WW_DIR/watchdog.sh"

  cat > "$WD_SERVICE" <<EOF
[Unit]
Description=WaterWall tunnel watchdog

[Service]
Type=oneshot
ExecStart=$WW_DIR/watchdog.sh
EOF
  cat > "$WD_TIMER" <<EOF
[Unit]
Description=Run WaterWall watchdog every 30 seconds

[Timer]
OnBootSec=60
OnUnitActiveSec=30
AccuracySec=5

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now "${SERVICE_NAME}-watchdog.timer" >/dev/null 2>&1
  ok "Watchdog enabled (checks every 30s, auto-restarts a broken tunnel)."
}

# ---------------------------------------------------------------------
#  Install flow
# ---------------------------------------------------------------------
choose_mode() {
  echo
  echo -e "${BOLD}Tunnel mode:${NC}"
  echo "  1) Reverse  (Kharej connects to Iran)   [recommended]"
  echo "  2) Direct   (Iran connects to Kharej)"
  local c; read -rp "Select [1]: " c
  [[ ${c:-1} == 2 ]] && MODE=direct || MODE=reverse
}

choose_ipver() {
  echo
  echo -e "${BOLD}Connection between the two servers:${NC}"
  echo "  1) IPv4   [default]"
  echo "  2) IPv6   (both servers need a working IPv6)"
  local c; read -rp "Select [1]: " c
  [[ ${c:-1} == 2 ]] && IPV6=1 || IPV6=0
}

read_ports() {
  while true; do
    ask "Ports to forward, comma separated (e.g. 443,8080,2053)" ""
    parse_ports "$REPLY" && break
    err "Enter valid ports separated by commas."
  done
}

read_base_port() {
  local need
  while true; do
    ask "Tunnel base port (port #i uses BASE+i)" "20000"
    if valid_port "$REPLY"; then
      need=$((10#$REPLY + ${#PORTS[@]} + ( UDP == 1 ? UDP_OFFSET : 0 )))
      if (( need <= 65535 )); then BASE=$((10#$REPLY)); return; fi
    fi
    err "Invalid base port (BASE + ports + 500 must be <= 65535)."
  done
}

read_peer() { # prompt allow_empty
  while true; do
    ask "$1" ""
    [[ -z $REPLY && $2 == 1 ]] && { PEER=""; return; }
    REPLY=${REPLY#[}; REPLY=${REPLY%]}
    if [[ $IPV6 == 1 ]]; then valid_ip6 "$REPLY" && break; err "Enter a valid IPv6 address."
    else valid_ip4 "$REPLY" && break; err "Enter a valid IPv4 address."; fi
  done
  PEER=$REPLY
}

save_state() {
  cat > "$STATE_FILE" <<EOF
ROLE=$ROLE
MODE=$MODE
PROFILE=$PROFILE
IPV6=$IPV6
UDP=$UDP
BASE=$BASE
PEER=$PEER
PORTS=$(IFS=,; echo "${PORTS[*]}")
INSTALLED="$(date '+%F %T')"
EOF
}

load_state() {
  [[ -f $STATE_FILE ]] || return 1
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  parse_ports "$PORTS" || return 1
  profile_vars
}

already_installed_check() {
  if [[ -f $STATE_FILE ]]; then
    warn "A tunnel is already installed on this server."
    ask_yn "Replace it with a new configuration?" n || return 1
    systemctl stop "$SERVICE_NAME" 2>/dev/null
    fw_cleanup
  fi
}

check_ipv6_route() {
  [[ $IPV6 == 1 ]] || return 0
  if ! ip -6 route get "${PEER:-2001:4860:4860::8888}" >/dev/null 2>&1; then
    warn "This server has no IPv6 route. IPv6 tunnel will not work until IPv6 is enabled."
    ask_yn "Continue anyway?" n || return 1
  fi
}

do_install() {
  local p busy=0
  clear
  if [[ $ROLE == server ]]; then echo -e "${BOLD}=== Install SERVER (Iran) ===${NC}"
  else echo -e "${BOLD}=== Install CLIENT (Kharej) ===${NC}"; fi
  local_ips
  already_installed_check || return
  choose_mode
  choose_ipver
  choose_profile
  [[ $ROLE == client ]] && warn "Use the SAME mode, IP version, ports (same order), UDP option and base port as the Iran server."
  read_ports
  UDP=0; ask_yn "Forward UDP on these ports too?" y && UDP=1
  read_base_port

  case "$ROLE-$MODE" in
    server-reverse) read_peer "Kharej server IP (for whitelist, empty = allow all)" 1 ;;
    server-direct)  read_peer "Kharej server IP" 0 ;;
    client-reverse) read_peer "Iran server IP" 0 ;;
    client-direct)  PEER="" ;;
  esac
  check_ipv6_route || return

  if [[ $ROLE == server ]]; then
    for p in "${PORTS[@]}"; do
      port_in_use tcp "$p" && { warn "TCP port $p is already used by another program."; busy=1; }
      [[ $UDP == 1 ]] && port_in_use udp "$p" && { warn "UDP port $p is already used by another program."; busy=1; }
    done
    (( busy )) && { ask_yn "Continue anyway?" n || return; }
  fi

  download_core || return
  generate_configs
  save_state
  apply_sysctl
  fw_open tcp "$FW_TCP"
  fw_open udp "$FW_UDP"
  create_service
  install_watchdog
  print_summary
}

print_summary() {
  local i=0 p tl=()
  for p in "${PORTS[@]}"; do i=$((i+1)); tl+=("$((BASE+i))"); done
  sleep 2
  echo
  echo -e "${BOLD}================ Summary ================${NC}"
  echo -e " Role      : ${GREEN}$ROLE$( [[ $ROLE == server ]] && echo ' (Iran)' || echo ' (Kharej)')${NC}"
  echo -e " Mode      : $MODE"
  echo -e " Link      : $( [[ $IPV6 == 1 ]] && echo IPv6 || echo IPv4)"
  echo -e " Profile   : $PROFILE"
  echo -e " Ports     : $(IFS=,; echo "${PORTS[*]}")"
  echo -e " UDP       : $( [[ $UDP == 1 ]] && echo "enabled (tunnel ports BASE+500+i, over TCP)" || echo disabled)"
  echo -e " Tunnel    : TCP ports ${tl[*]}"
  echo -e " Peer IP   : ${PEER:-any}"
  echo -e " Core      : $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo -e " Service   : ${GREEN}running${NC}"
  else
    echo -e " Service   : ${RED}not running${NC} -> journalctl -u $SERVICE_NAME -n 50"
  fi
  echo -e "${BOLD}=========================================${NC}"
  if [[ $ROLE == server ]]; then
    info "Now run this script on Kharej and choose 'Install Client' with the same values."
    info "Users connect to the Iran server IPv4 on ports: $(IFS=,; echo "${PORTS[*]}")"
  else
    info "Your service (Xray/V2Ray/...) must listen on 127.0.0.1 or 0.0.0.0, ports: $(IFS=,; echo "${PORTS[*]}")"
  fi
}

# ---------------------------------------------------------------------
#  Status / profile / update / remove
# ---------------------------------------------------------------------
show_status() {
  clear; echo -e "${BOLD}=== Tunnel Status ===${NC}"
  load_state || { warn "No tunnel installed."; pause; return; }
  local pf=$PEER; [[ $PEER == *:* ]] && pf="[$PEER]"
  echo " Role      : $ROLE"
  echo " Mode      : $MODE"
  echo " Link      : $( [[ $IPV6 == 1 ]] && echo IPv6 || echo IPv4)"
  echo " Profile   : $PROFILE"
  echo " Ports     : $PORTS"
  echo " UDP       : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo " Base port : $BASE"
  echo " Peer IP   : ${PEER:-any}"
  echo " Core      : $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  echo " BBR       : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
  echo
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo -e " Service   : ${GREEN}● running${NC} since $(systemctl show -p ActiveEnterTimestamp --value "$SERVICE_NAME")"
  else
    echo -e " Service   : ${RED}● stopped${NC}"
  fi
  if systemctl is-active --quiet "${SERVICE_NAME}-watchdog.timer"; then
    echo -e " Watchdog  : ${GREEN}● active${NC}"
  else
    echo -e " Watchdog  : ${RED}● inactive${NC}"
  fi
  if [[ -n $PEER ]]; then
    echo " Tunnel connections to peer: $(ss -Htn state established "dst $pf" 2>/dev/null | wc -l)"
  fi
  echo
  echo -e "${BOLD}Listening (Waterwall):${NC}"
  ss -tulnp 2>/dev/null | grep -i waterwall | awk '{print "  "$1"  "$5}' || true
  echo
  echo -e "${BOLD}Watchdog log:${NC}"
  tail -n 5 "$WW_DIR/log/watchdog.log" 2>/dev/null || echo "  (empty)"
  echo
  echo -e "${BOLD}Core log:${NC}"
  journalctl -u "$SERVICE_NAME" -n 10 --no-pager -o cat 2>/dev/null
  echo
  echo "  r) Restart   l) Live log   Enter) Back"
  local c; read -rp "> " c
  case $c in
    r|R) systemctl restart "$SERVICE_NAME" && ok "Restarted."; sleep 1 ;;
    l|L) journalctl -u "$SERVICE_NAME" -f ;;
  esac
}

change_profile() {
  clear; echo -e "${BOLD}=== Change Profile ===${NC}"
  load_state || { warn "No tunnel installed."; return; }
  echo " Current profile: $PROFILE"
  choose_profile
  generate_configs
  save_state
  apply_sysctl
  create_service
  install_watchdog
  sleep 2
  systemctl is-active --quiet "$SERVICE_NAME" && ok "Tunnel restarted with profile '$PROFILE'." \
    || err "Service did not start -> journalctl -u $SERVICE_NAME -n 50"
  info "Set the same profile on the other server too."
}

update_core() {
  clear; echo -e "${BOLD}=== Update WaterWall Core ===${NC}"
  load_state || { warn "No tunnel installed."; return; }
  echo " Installed: $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  download_core || { systemctl start "$SERVICE_NAME"; return; }
  systemctl restart "$SERVICE_NAME"
  warn "Update the other server too. Both servers must run the same core version."
}

uninstall_tunnel() {
  clear; echo -e "${BOLD}=== Remove & Uninstall Tunnel ===${NC}"
  if [[ ! -d $WW_DIR && ! -f $SERVICE_FILE ]]; then warn "Nothing to remove."; return; fi
  ask_yn "Stop the tunnel and delete WaterWall, configs, watchdog and tuning?" n || return
  systemctl disable --now "${SERVICE_NAME}-watchdog.timer" >/dev/null 2>&1
  systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1
  rm -f "$SERVICE_FILE" "$WD_SERVICE" "$WD_TIMER" /run/waterwall-wd.fail
  systemctl daemon-reload
  fw_cleanup
  rm -rf "$WW_DIR"
  rm -f "$SYSCTL_FILE" /etc/modules-load.d/waterwall-bbr.conf
  sysctl --system >/dev/null 2>&1
  ok "Tunnel removed and WaterWall uninstalled."
}

# ---------------------------------------------------------------------
#  Menu
# ---------------------------------------------------------------------
main_menu() {
  local c st
  while true; do
    clear
    st="${RED}not installed${NC}"
    if [[ -f $STATE_FILE ]]; then
      # shellcheck disable=SC1090
      ( source "$STATE_FILE"; echo "$ROLE/$MODE/$PROFILE" ) > /tmp/.ww_st 2>/dev/null
      if systemctl is-active --quiet "$SERVICE_NAME"; then st="${GREEN}running${NC} ($(cat /tmp/.ww_st))"
      else st="${YELLOW}stopped${NC} ($(cat /tmp/.ww_st))"; fi
    fi
    echo -e "${CYAN}╔══════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}${BOLD}       WaterWall Tunnel Manager v2        ${NC}${CYAN}║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════╝${NC}"
    echo -e "  Tunnel: $st"
    echo
    echo "  1) Install Server  (Iran)"
    echo "  2) Install Client  (Kharej)"
    echo "  3) Status"
    echo "  4) Change Profile  (default / fast / gaming / speed / turbo)"
    echo "  5) Update WaterWall Core"
    echo "  6) Remove & Uninstall Tunnel"
    echo "  0) Exit"
    echo
    read -rp "Select an option: " c
    case $c in
      1) ROLE=server; do_install; pause ;;
      2) ROLE=client; do_install; pause ;;
      3) show_status ;;
      4) change_profile; pause ;;
      5) update_core; pause ;;
      6) uninstall_tunnel; pause ;;
      0) exit 0 ;;
      *) err "Invalid option"; sleep 1 ;;
    esac
  done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  require_root
  main_menu
fi
