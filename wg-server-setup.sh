#!/usr/bin/env bash
# wg-server-setup.sh - add a WireGuard server interface on Ubuntu/Debian.
#
# Usage: sudo ./wg-server-setup.sh [-p PORT] [-i ADDRESS[/PREFIX]] [-n NAME] [-y] [-h]
#   (no options)  everything is chosen automatically: interface name,
#                 UDP port and VPN subnet (first free ones)
#   -p PORT       UDP listen port (must be free)
#   -i ADDR       server VPN address, e.g. 10.8.1.1 or 10.8.1.1/24 (must not overlap)
#   -n NAME       interface name, e.g. wg1 (must not exist)
#   -y            do not ask: accept the plan and the firewall rules
#   -h            show this help
#
# Options can be given in any order. The script shows a plan and asks before
# changing anything. It never overwrites or deletes existing files. If it fails
# half way, it removes only what this run created.
# IPv4 only.

set -euo pipefail

if [[ -n ${WG_SETUP_TEST:-} ]]; then
  : "${WG_DIR:?}" "${SYSCTL_DIR:?}" "${SYSCTL_SCAN:?}"
else
  WG_DIR=/etc/wireguard
  SYSCTL_DIR=/etc/sysctl.d
  SYSCTL_SCAN="/etc/sysctl.conf /etc/sysctl.d /run/sysctl.d /usr/lib/sysctl.d"
fi

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }
info() { echo "==> $*"; }

usage() {
  cat <<'EOF'
Usage: sudo ./wg-server-setup.sh [-p PORT] [-i ADDRESS[/PREFIX]] [-n NAME] [-y] [-h]
  (no options)  everything is chosen automatically: interface name,
                UDP port and VPN subnet (first free ones)
  -p PORT       UDP listen port (must be free)
  -i ADDR       server VPN address, e.g. 10.8.1.1 or 10.8.1.1/24 (must not overlap)
  -n NAME       interface name, e.g. wg1 (must not exist)
  -y            do not ask: accept the plan and the firewall rules
  -h            show this help
EOF
}

# ---------------------------------------------------------------- IPv4 helpers
valid_ip() {
  local ip=$1 o
  [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  local IFS=.
  for o in $ip; do (( 10#$o <= 255 )) || return 1; done
}

ip2int() {
  local IFS=. a
  read -ra a <<<"$1"
  echo $(( (10#${a[0]} << 24) + (10#${a[1]} << 16) + (10#${a[2]} << 8) + 10#${a[3]} ))
}

int2ip() {
  local n=$1
  echo "$(( (n >> 24) & 255 )).$(( (n >> 16) & 255 )).$(( (n >> 8) & 255 )).$(( n & 255 ))"
}

# cidr_range A.B.C.D[/P]  ->  sets RS (first address) and RE (last address)
cidr_range() {
  local c=$1 ip p n mask
  ip=${c%/*}
  if [[ $c == */* ]]; then p=${c#*/}; else p=32; fi
  n=$(ip2int "$ip")
  if (( p == 0 )); then mask=0; else mask=$(( (0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF )); fi
  RS=$(( n & mask ))
  RE=$(( RS | (~mask & 0xFFFFFFFF) ))
}

overlaps() {
  local s1 e1
  cidr_range "$1"; s1=$RS; e1=$RE
  cidr_range "$2"
  (( s1 <= RE && RS <= e1 ))
}

# ---------------------------------------------------------------- config parsing
# conf_values FILE KEY -> the comma-separated values of KEY, one per line
conf_values() {
  awk -v k="$(echo "$2" | tr 'A-Z' 'a-z')" '
    { l = $0; sub(/#.*/, "", l)
      if (tolower(l) ~ "^[ \t]*" k "[ \t]*=") {
        sub(/^[^=]*=/, "", l)
        n = split(l, a, ",")
        for (i = 1; i <= n; i++) { gsub(/[ \t\r]/, "", a[i]); if (a[i] != "") print a[i] }
      } }' "$1" 2>/dev/null || true
}

# ---------------------------------------------------------------- state
USED_NETS=(); USED_SRC=()
USED_PORTS=" "
CREATED=()
STARTED=0; DONE=0; UNIT_ENABLED=0
UFW_PORT_ADDED=0; UFW_ROUTE_ADDED=0
NAME=""; PORT=""; ADDR=""; SUBNET=""; OUT_IF=""
TTY_OPEN=0

add_used() { # cidr source
  local c=$1 p=32
  [[ $c == */* ]] && p=${c#*/}
  valid_ip "${c%/*}" || return 0
  [[ $p =~ ^[0-9]+$ ]] || return 0
  (( p >= 8 )) || return 0          # default-route style entries overlap everything
  USED_NETS+=("$c"); USED_SRC+=("$2")
}

conflicts_for() { # cidr -> one line per overlapping network
  local c=$1 i
  for i in "${!USED_NETS[@]}"; do
    if overlaps "$c" "${USED_NETS[$i]}"; then echo "${USED_SRC[$i]} (${USED_NETS[$i]})"; fi
  done
  return 0
}

gather_used() {
  local a b f n v
  while read -r a b; do
    [[ -n $b ]] && add_used "$b" "interface $a"
  done < <(ip -4 -o addr show 2>/dev/null | awk '{print $2, $4}')
  while read -r a; do
    [[ -n $a ]] && add_used "$a" "route"
  done < <(ip -4 route show 2>/dev/null | awk '$1 ~ /^[0-9]/ {print $1}')
  for f in "$WG_DIR"/*.conf; do
    [[ -e $f ]] || continue
    n=$(basename "$f" .conf)
    while read -r v; do [[ -n $v ]] && add_used "$v" "$n config"; done < <(conf_values "$f" Address)
    while read -r v; do [[ -n $v ]] && add_used "$v" "$n peer routes"; done < <(conf_values "$f" AllowedIPs)
    while read -r v; do [[ $v =~ ^[0-9]+$ ]] && USED_PORTS+="$v "; done < <(conf_values "$f" ListenPort)
  done
  while read -r v; do
    v=${v##*:}
    [[ $v =~ ^[0-9]+$ ]] && USED_PORTS+="$v "
  done < <(ss -uln 2>/dev/null | awk 'NR>1 {print $4}')
  return 0
}

port_used() { [[ $USED_PORTS == *" $1 "* ]]; }

name_free() {
  local n=$1
  [[ ! -e $WG_DIR/$n.conf && ! -e $WG_DIR/$n.key && ! -e $WG_DIR/$n.pub ]] || return 1
  ! ip link show "$n" >/dev/null 2>&1
}

pick_subnet() {
  local base k cand
  for base in 10.8 10.9 10.10 10.11 10.12; do
    for (( k = 0; k <= 255; k++ )); do
      cand="$base.$k.1/24"
      if [[ -z $(conflicts_for "$cand") ]]; then echo "$cand"; return 0; fi
    done
  done
  return 1
}

# ---------------------------------------------------------------- questions
# ask PROMPT DEFAULT(y|n): returns 0 for yes. Reads from the terminal, because
# stdin is the script itself when it is run as: curl ... | sudo bash
ask() {
  local prompt=$1 def=$2 ans hint src=/dev/tty
  if (( ASSUME_YES )); then return 0; fi
  if (( ! TTY_OPEN )); then
    if [[ -n ${WG_SETUP_TEST:-} && -n ${WG_SETUP_INPUT:-} ]]; then src=$WG_SETUP_INPUT; fi
    { exec 3<"$src"; } 2>/dev/null \
      || die "no terminal available to ask for confirmation. Nothing was changed. Re-run with -y to accept the plan without asking."
    TTY_OPEN=1
  fi
  if [[ $def == y ]]; then hint="[Y/n]"; else hint="[y/N]"; fi
  printf '%s %s ' "$prompt" "$hint" >&2
  IFS= read -r ans <&3 || { echo >&2; return 1; }
  ans=${ans,,}
  if [[ -z $ans ]]; then [[ $def == y ]]; return; fi
  [[ $ans == y || $ans == yes ]]
}

ufw_active() { command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; }
firewalld_active() { command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; }

ipfwd_ok() {
  [[ $(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0) == 1 ]] || return 1
  # shellcheck disable=SC2086
  grep -rhsE '^[[:space:]]*net\.ipv4\.ip_forward[[:space:]]*=[[:space:]]*1' $SYSCTL_SCAN 2>/dev/null | grep -q .
}

# ---------------------------------------------------------------- file creation
# new_file PATH [MODE]  (content on stdin). Never overwrites: the content is
# written to a temp file and hard-linked into place, which fails if PATH exists.
new_file() {
  local f=$1 mode=${2:-} tmp
  tmp=$(mktemp "$(dirname "$f")/.wgsetup.XXXXXX")
  cat > "$tmp" || { rm -f "$tmp"; die "could not write $f"; }
  if ln "$tmp" "$f" 2>/dev/null; then
    rm -f "$tmp"
    [[ -n $mode ]] && chmod "$mode" "$f"
    CREATED+=("$f")
  else
    rm -f "$tmp"
    die "$f already exists; not overwriting it"
  fi
}

cleanup() {
  local rc=$? f
  trap - EXIT
  if (( rc != 0 && STARTED && ! DONE )); then
    set +e
    echo "Setup failed. Undoing only what this run created..." >&2
    if (( UNIT_ENABLED )); then systemctl disable --now "wg-quick@$NAME" >/dev/null 2>&1; fi
    if [[ -n $NAME ]] && ip link show "$NAME" >/dev/null 2>&1; then ip link delete "$NAME" >/dev/null 2>&1; fi
    if (( UFW_PORT_ADDED )); then ufw delete allow "$PORT/udp" >/dev/null 2>&1; fi
    if (( UFW_ROUTE_ADDED )); then ufw route delete allow in on "$NAME" out on "$OUT_IF" from "$SUBNET" >/dev/null 2>&1; fi
    for f in ${CREATED[@]+"${CREATED[@]}"}; do rm -f -- "$f"; done
    echo "Done undoing. Existing files and rules were not touched." >&2
  fi
  exit "$rc"
}

# ---------------------------------------------------------------- main
main() {
  local REQ_PORT="" REQ_ADDR="" REQ_NAME="" opt
  ASSUME_YES=0

  while getopts ":p:i:n:yfh" opt; do
    case $opt in
      p) REQ_PORT=$OPTARG ;;
      i) REQ_ADDR=$OPTARG ;;
      n) REQ_NAME=$OPTARG ;;
      y) ASSUME_YES=1 ;;
      f) die "-f was removed: if ufw is active, the script now offers to add the firewall rules itself" ;;
      h) usage; exit 0 ;;
      :) die "option -$OPTARG needs a value (see -h)" ;;
      \?) die "unknown option -$OPTARG (see -h)" ;;
    esac
  done
  shift $((OPTIND - 1))
  [[ $# -eq 0 ]] || die "unexpected argument: $1 (see -h)"

  [[ $EUID -eq 0 ]] || die "run as root, e.g. sudo $0"
  command -v ip >/dev/null || die "the 'ip' command is required (package iproute2)"
  command -v ss >/dev/null || die "the 'ss' command is required (package iproute2)"

  local PKGS=()
  command -v wg >/dev/null || PKGS+=(wireguard)
  command -v iptables >/dev/null || PKGS+=(iptables)
  if (( ${#PKGS[@]} )); then
    command -v apt-get >/dev/null || die "missing ${PKGS[*]} and this system has no apt (Ubuntu/Debian only)"
  fi

  OUT_IF=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -n $OUT_IF ]] || die "could not detect the default network interface"

  gather_used

  # ---- what already exists
  local f n a p st existing=()
  for f in "$WG_DIR"/*.conf; do
    [[ -e $f ]] || continue
    n=$(basename "$f" .conf)
    a=$(conf_values "$f" Address | sed -n 1p)
    p=$(conf_values "$f" ListenPort | sed -n 1p)
    st=down; ip link show "$n" >/dev/null 2>&1 && st=up
    existing+=("$(printf '  %-8s %-18s UDP %-6s %s' "$n" "${a:--}" "${p:--}" "$st")")
  done
  if command -v wg >/dev/null; then
    for n in $(wg show interfaces 2>/dev/null || true); do
      [[ -e $WG_DIR/$n.conf ]] || existing+=("$(printf '  %-8s %-18s UDP %-6s %s' "$n" "?" "?" "up (no config file in $WG_DIR)")")
    done
  fi

  # ---- interface name
  if [[ -n $REQ_NAME ]]; then
    [[ $REQ_NAME =~ ^[A-Za-z0-9_=+.-]{1,15}$ ]] || die "invalid interface name: $REQ_NAME (max 15 characters: letters, digits, _ = + . -)"
    name_free "$REQ_NAME" || die "interface name $REQ_NAME is already in use (config, key, or live interface). Nothing was changed."
    NAME=$REQ_NAME
  else
    for (( n = 0; n < 100; n++ )); do
      if name_free "wg$n"; then NAME="wg$n"; break; fi
    done
    [[ -n $NAME ]] || die "no free interface name wg0..wg99"
  fi

  # ---- port
  if [[ -n $REQ_PORT ]]; then
    [[ $REQ_PORT =~ ^[0-9]+$ ]] && (( REQ_PORT >= 1 && REQ_PORT <= 65535 )) || die "invalid port: $REQ_PORT"
    port_used "$REQ_PORT" && die "UDP port $REQ_PORT is already in use or configured by another WireGuard interface. Nothing was changed."
    PORT=$REQ_PORT
  else
    for (( p = 51820; p <= 65535; p++ )); do
      if ! port_used "$p"; then PORT=$p; break; fi
    done
    [[ -n $PORT ]] || die "no free UDP port found"
  fi

  # ---- address / subnet
  if [[ -n $REQ_ADDR ]]; then
    [[ $REQ_ADDR == */* ]] || REQ_ADDR="$REQ_ADDR/24"
    local ip=${REQ_ADDR%/*} pre=${REQ_ADDR#*/}
    valid_ip "$ip" && [[ $pre =~ ^[0-9]+$ ]] || die "invalid address: $REQ_ADDR"
    (( pre >= 8 && pre <= 30 )) || die "prefix must be between /8 and /30"
    cidr_range "$REQ_ADDR"
    (( $(ip2int "$ip") != RS && $(ip2int "$ip") != RE )) || die "$ip is the network or broadcast address of $REQ_ADDR; use a host address"
    local clash
    clash=$(conflicts_for "$REQ_ADDR")
    if [[ -n $clash ]]; then
      echo "ERROR: $REQ_ADDR overlaps:" >&2
      echo "$clash" | sed 's/^/  /' >&2
      die "Nothing was changed."
    fi
    ADDR=$REQ_ADDR
  else
    ADDR=$(pick_subnet) || die "no free 10.x.x.0/24 subnet found; choose one with -i"
  fi
  cidr_range "$ADDR"
  SUBNET="$(int2ip "$RS")/${ADDR#*/}"

  # ---- plan
  local pers_note ufw_state
  if ipfwd_ok; then pers_note="already on and persistent: no change"
  else pers_note="will create $SYSCTL_DIR/99-wireguard-$NAME.conf and turn it on"; fi
  if ufw_active; then ufw_state=active
  else ufw_state=none; fi

  echo
  if (( ${#existing[@]} )); then
    echo "WireGuard already configured on this server:"
    printf '%s\n' "${existing[@]}"
    echo "This run adds a separate, additional interface and does not touch the above."
  else
    echo "No WireGuard interface is configured on this server yet."
  fi
  echo
  echo "Plan:"
  printf '  %-20s %s\n' "Interface" "$NAME"
  printf '  %-20s %s\n' "Server address" "$ADDR  (subnet $SUBNET)"
  printf '  %-20s %s\n' "Listen port" "UDP $PORT"
  printf '  %-20s %s\n' "Outbound interface" "$OUT_IF"
  printf '  %-20s %s\n' "New files" "$WG_DIR/$NAME.conf, $NAME.key, $NAME.pub (new key pair; nothing is overwritten)"
  printf '  %-20s %s\n' "IP forwarding" "$pers_note"
  printf '  %-20s %s\n' "NAT" "MASQUERADE for $SUBNET out $OUT_IF, in the config's PostUp/PostDown (active only while $NAME is up)"
  if (( ${#PKGS[@]} )); then printf '  %-20s %s\n' "Packages" "install ${PKGS[*]}"; fi
  printf '  %-20s %s\n' "Service" "enable and start wg-quick@$NAME"
  if [[ $ufw_state == active ]]; then
    printf '  %-20s %s\n' "Firewall" "ufw is active: you will be asked about 2 rules after this"
  elif firewalld_active; then
    printf '  %-20s %s\n' "Firewall" "firewalld is active; this script does not manage it. Allow UDP $PORT and forwarding for $NAME yourself."
  else
    printf '  %-20s %s\n' "Firewall" "no active ufw: no firewall rules are added. Make sure UDP $PORT is allowed (also in any cloud firewall)."
  fi
  echo

  ask "Proceed with this plan?" n || { echo "Cancelled. Nothing was changed."; exit 0; }

  local FW_ADD=0
  if [[ $ufw_state == active ]]; then
    echo >&2
    echo "ufw is active. Clients cannot connect unless these rules exist:" >&2
    echo "  ufw allow $PORT/udp" >&2
    echo "  ufw route allow in on $NAME out on $OUT_IF from $SUBNET" >&2
    if ask "Add these ufw rules?" y; then
      FW_ADD=1
    else
      warn "Skipping firewall rules. The VPN will not work until UDP $PORT is allowed and forwarding from $NAME to $OUT_IF is permitted."
    fi
  fi

  # ---- apply (from here on, failures roll back what this run created)
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  STARTED=1
  export DEBIAN_FRONTEND=noninteractive
  if (( ${#PKGS[@]} )); then
    info "Installing: ${PKGS[*]}"
    apt-get update -qq
    apt-get install -y -qq "${PKGS[@]}"
  fi

  umask 077
  [[ -d $WG_DIR ]] || mkdir -m 700 "$WG_DIR"

  info "Generating key pair for $NAME"
  local priv pub
  priv=$(wg genkey)
  new_file "$WG_DIR/$NAME.key" <<<"$priv"
  pub=$(wg pubkey <<<"$priv")
  new_file "$WG_DIR/$NAME.pub" <<<"$pub"

  if ! ipfwd_ok; then
    info "Enabling IP forwarding"
    new_file "$SYSCTL_DIR/99-wireguard-$NAME.conf" 644 <<<"net.ipv4.ip_forward=1"
    sysctl -q -w net.ipv4.ip_forward=1
  fi

  info "Writing $WG_DIR/$NAME.conf"
  new_file "$WG_DIR/$NAME.conf" <<EOF
# Generated by wg-server-setup.sh. Add one [Peer] block per client.
[Interface]
Address = $ADDR
ListenPort = $PORT
PrivateKey = $priv
PostUp = iptables -t nat -A POSTROUTING -s $SUBNET -o $OUT_IF -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -s $SUBNET -o $OUT_IF -j MASQUERADE
EOF
  priv=""

  if (( FW_ADD )); then
    info "Adding ufw rules"
    local out
    out=$(ufw allow "$PORT/udp" comment "wireguard $NAME" 2>&1); echo "$out"
    [[ $out == *Skipping* ]] || UFW_PORT_ADDED=1
    out=$(ufw route allow in on "$NAME" out on "$OUT_IF" from "$SUBNET" comment "wireguard $NAME" 2>&1); echo "$out"
    [[ $out == *Skipping* ]] || UFW_ROUTE_ADDED=1
  fi

  info "Starting wg-quick@$NAME"
  UNIT_ENABLED=1
  systemctl enable --now "wg-quick@$NAME"
  DONE=1

  echo
  echo "Done."
  echo "  Interface:      $NAME  ($ADDR, UDP $PORT)"
  echo "  Server pubkey:  $pub"
  echo "  Config:         $WG_DIR/$NAME.conf"
  if (( ! FW_ADD )); then
    echo "  Firewall:       no rules were added by this script. Open UDP $PORT (and any cloud firewall) yourself."
  else
    echo "  Firewall:       ufw rules added. If this server is behind a cloud firewall, open UDP $PORT there too."
  fi
  echo
  echo "Add each client as a [Peer] block in $WG_DIR/$NAME.conf, with AllowedIPs = <client-ip>/32, then apply it without dropping the tunnel:"
  echo "  sudo bash -c 'wg syncconf $NAME <(wg-quick strip $NAME)'"
}

[[ -n ${WG_SETUP_SOURCE_ONLY:-} ]] || main "$@"
