#!/usr/bin/env bash
# wg-server-setup.sh - add a WireGuard server interface on Ubuntu/Debian,
# and add clients to it.
#
# Server setup:
#   sudo ./wg-server-setup.sh [-p PORT] [-i ADDRESS[/PREFIX]] [-n NAME] [-y]
#   (no options)  everything is chosen automatically: interface name,
#                 UDP port and VPN subnet (first free ones)
#   -p PORT       UDP listen port (must be free)
#   -i ADDR       server VPN address, e.g. 10.8.1.1 or 10.8.1.1/24 (must not overlap)
#   -n NAME       interface name, e.g. wg1 (must not exist)
#
# Add a client:
#   sudo ./wg-server-setup.sh -c CLIENT [-n IFACE] [-k PUBKEY] [-i IP] [-e HOST[:PORT]] [-d DNS] [-y]
#   -c CLIENT     client name, e.g. laptop (must not exist on that interface)
#   -n IFACE      server interface to add it to (asked if there are several)
#   -k PUBKEY     the client's own public key (otherwise asked; Enter generates a key pair)
#   -i IP         client VPN address (default: next free one in the interface's subnet)
#   -e HOST       endpoint the client connects to (default: this server's public IPv4)
#   -d DNS        DNS servers for the client (default: 1.1.1.1, 1.0.0.1)
#
#   -y            do not ask: accept the plan (and the firewall rules / a generated key)
#   -h            show this help
#
# Options can be given in any order. The script shows a plan and asks before
# changing anything. It never overwrites or deletes existing files. If it fails
# half way, it undoes only what this run did.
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
Server setup:
  sudo ./wg-server-setup.sh [-p PORT] [-i ADDRESS[/PREFIX]] [-n NAME] [-y]
  (no options)  everything is chosen automatically: interface name,
                UDP port and VPN subnet (first free ones)
  -p PORT       UDP listen port (must be free)
  -i ADDR       server VPN address, e.g. 10.8.1.1 or 10.8.1.1/24 (must not overlap)
  -n NAME       interface name, e.g. wg1 (must not exist)

Add a client:
  sudo ./wg-server-setup.sh -c CLIENT [-n IFACE] [-k PUBKEY] [-i IP] [-e HOST[:PORT]] [-d DNS] [-y]
  -c CLIENT     client name, e.g. laptop (must not exist on that interface)
  -n IFACE      server interface to add it to (asked if there are several)
  -k PUBKEY     the client's own public key (otherwise asked; Enter generates a key pair)
  -i IP         client VPN address (default: next free one in the interface's subnet)
  -e HOST       endpoint the client connects to (default: this server's public IPv4)
  -d DNS        DNS servers for the client (default: 1.1.1.1, 1.0.0.1)

  -y            do not ask: accept the plan (and the firewall rules / a generated key)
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
MODE=server
PEER_LIVE=0; CONF_SIZE=""; C_PUB=""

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
open_tty() {
  local src=/dev/tty
  (( TTY_OPEN )) && return 0
  if [[ -n ${WG_SETUP_TEST:-} && -n ${WG_SETUP_INPUT:-} ]]; then src=$WG_SETUP_INPUT; fi
  { exec 3<"$src"; } 2>/dev/null || return 1
  TTY_OPEN=1
}

# ask_line PROMPT -> sets LINE to the answer (spaces trimmed). Returns 1 when
# there is no terminal or the input ended.
ask_line() {
  LINE=""
  open_tty || return 1
  printf '%s ' "$1" >&2
  IFS= read -r LINE <&3 || { echo >&2; return 1; }
  LINE=$(printf '%s' "$LINE" | tr -d ' \t\r')
}

ask() {
  local prompt=$1 def=$2 ans hint
  if (( ASSUME_YES )); then return 0; fi
  open_tty || die "no terminal available to ask for confirmation. Nothing was changed. Re-run with -y to accept the plan without asking."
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
  if (( rc != 0 && STARTED && ! DONE )) && [[ $MODE == client ]]; then
    set +e
    echo "Adding the client failed. Undoing only what this run did..." >&2
    if (( PEER_LIVE )); then wg set "$NAME" peer "$C_PUB" remove >/dev/null 2>&1; fi
    if [[ -n $CONF_SIZE ]]; then truncate -s "$CONF_SIZE" "$WG_DIR/$NAME.conf"; fi
    for f in ${CREATED[@]+"${CREATED[@]}"}; do rm -f -- "$f"; done
    echo "Done undoing. $WG_DIR/$NAME.conf is back to how it was." >&2
  elif (( rc != 0 && STARTED && ! DONE )); then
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

# ---------------------------------------------------------------- clients
valid_pubkey() { [[ $1 =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]]; }

private_ip() {
  local n
  n=$(ip2int "$1")
  (( (n >> 24) == 10 || (n >> 24) == 127 || (n >> 20) == (172 << 4 | 1) \
     || (n >> 16) == (192 << 8 | 168) || (n >> 16) == (169 << 8 | 254) \
     || (n >> 22) == (100 << 2 | 1) ))
}

# server_pubkey IFACE -> public key derived from the config's PrivateKey,
# or the IFACE.pub file if the config has none.
server_pubkey() {
  local k
  k=$(conf_values "$WG_DIR/$1.conf" PrivateKey | sed -n 1p)
  if [[ -n $k ]]; then wg pubkey <<<"$k" 2>/dev/null && return 0; fi
  [[ -s $WG_DIR/$1.pub ]] && head -1 "$WG_DIR/$1.pub"
}

# detect_endpoint -> sets EHOST to this server's public IPv4 (and ENDPOINT_NOTE).
# Uses the default interface's own address when it is public; otherwise asks
# a "what is my IP" service; as a last resort uses the local address.
detect_endpoint() {
  local out_if ip url
  out_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
  ip=$(ip -4 -o addr show 2>/dev/null | awk -v d="$out_if" '$2 == d {sub(/\/.*/, "", $4); print $4; exit}')
  if [[ -n $ip ]] && valid_ip "$ip" && ! private_ip "$ip"; then EHOST=$ip; return 0; fi
  for url in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    local got=""
    if command -v curl >/dev/null; then got=$(curl -fsS4 --max-time 5 "$url" 2>/dev/null | tr -d ' \r\n' || true)
    elif command -v wget >/dev/null; then got=$(wget -qO- -4 --timeout=5 "$url" 2>/dev/null | tr -d ' \r\n' || true)
    fi
    if [[ -n $got ]] && valid_ip "$got"; then EHOST=$got; ENDPOINT_NOTE="detected via ${url#https://}"; return 0; fi
  done
  if [[ -n $ip ]]; then EHOST=$ip; ENDPOINT_NOTE="LOCAL address: public IP could not be detected"; return 0; fi
  return 1
}

add_client() {
  local CNAME=$1 REQ_IF=$2 HAVE_K=$3 KEY=$4 REQ_IP=$5 HAVE_E=$6 ENDPOINT=$7 HAVE_D=$8 DNS=$9
  local f n a p st i
  MODE=client

  [[ $CNAME =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] \
    || die "invalid client name: $CNAME (1-32 characters: letters, digits, _ . -; must start with a letter or digit)"
  command -v ip >/dev/null || die "the 'ip' command is required (package iproute2)"
  command -v wg >/dev/null || die "WireGuard is not installed. Set up a server first: sudo ./wg-server-setup.sh"

  # ---- which server interface
  local IFS_LIST=() IFS_ROWS=()
  for f in "$WG_DIR"/*.conf; do
    [[ -e $f ]] || continue
    n=$(basename "$f" .conf)
    p=$(conf_values "$f" ListenPort | sed -n 1p)
    a=$(conf_values "$f" Address | grep -E '^[0-9.]+/[0-9]+$' | sed -n 1p || true)
    [[ -n $p && -n $a ]] || continue          # not a server config (or IPv6 only)
    st=down; ip link show "$n" >/dev/null 2>&1 && st=up
    local peers
    peers=$(grep -ciE '^[[:space:]]*\[peer\]' "$f" || true)
    IFS_LIST+=("$n")
    IFS_ROWS+=("$(printf '%-8s %-18s UDP %-6s %-5s %s peer(s)' "$n" "$a" "$p" "$st" "$peers")")
  done
  (( ${#IFS_LIST[@]} )) || die "no WireGuard server is set up in $WG_DIR. Set one up first: sudo ./wg-server-setup.sh"

  if [[ -n $REQ_IF ]]; then
    for n in "${IFS_LIST[@]}"; do [[ $n == "$REQ_IF" ]] && NAME=$n; done
    if [[ -z $NAME ]]; then
      echo "ERROR: $REQ_IF is not a WireGuard server interface with a config in $WG_DIR. Available:" >&2
      printf '  %s\n' "${IFS_ROWS[@]}" >&2
      exit 1
    fi
  elif (( ${#IFS_LIST[@]} == 1 )); then
    NAME=${IFS_LIST[0]}
  else
    echo "This server has several WireGuard interfaces:" >&2
    for i in "${!IFS_ROWS[@]}"; do printf '  %d) %s\n' $((i + 1)) "${IFS_ROWS[$i]}" >&2; done
    (( ASSUME_YES )) && die "with -y, choose the interface with -n (e.g. -n ${IFS_LIST[0]}). Nothing was changed."
    local tries
    for (( tries = 0; tries < 3; tries++ )); do
      ask_line "Add the client to which one? [1-${#IFS_LIST[@]} or name]" \
        || die "no terminal to ask which interface. Choose it with -n (e.g. -n ${IFS_LIST[0]}). Nothing was changed."
      if [[ $LINE =~ ^[0-9]+$ ]] && (( LINE >= 1 && LINE <= ${#IFS_LIST[@]} )); then NAME=${IFS_LIST[$((LINE - 1))]}; break; fi
      for n in "${IFS_LIST[@]}"; do [[ $n == "$LINE" ]] && NAME=$n; done
      [[ -n $NAME ]] && break
      echo "Not one of the listed interfaces." >&2
    done
    [[ -n $NAME ]] || die "no interface chosen. Nothing was changed."
  fi

  local CONF=$WG_DIR/$NAME.conf CDIR=$WG_DIR/clients/$NAME
  local SADDR SPORT LIVE=0
  SADDR=$(conf_values "$CONF" Address | grep -E '^[0-9.]+/[0-9]+$' | sed -n 1p || true)
  SPORT=$(conf_values "$CONF" ListenPort | sed -n 1p)
  ip link show "$NAME" >/dev/null 2>&1 && LIVE=1

  # ---- duplicate name
  local CFILE=$CDIR/$CNAME.conf
  [[ ! -e $CFILE ]] || die "a client named $CNAME already exists on $NAME ($CFILE). Pick another name. Nothing was changed."
  grep -qE "^# Client: $(printf '%s' "$CNAME" | sed 's/[.]/\\./g')( |$)" "$CONF" \
    && die "a client named $CNAME is already in $CONF. Pick another name. Nothing was changed."

  # ---- client address: every address taken in this interface's subnet
  local SPRE=${SADDR#*/} NS NE
  cidr_range "$SADDR"; NS=$RS; NE=$RE
  local TAKEN=() v
  while read -r v; do     # the server's own address(es): just the host part
    valid_ip "${v%/*}" && TAKEN+=("$(ip2int "${v%/*}") $(ip2int "${v%/*}")")
  done < <(conf_values "$CONF" Address)
  while read -r v; do
    [[ -n $v ]] || continue
    valid_ip "${v%/*}" || continue
    [[ $v != */* ]] || (( ${v#*/} >= 8 )) || continue   # a 0.0.0.0/0 style route is not an address
    cidr_range "$v"; TAKEN+=("$RS $RE")
  done < <(conf_values "$CONF" AllowedIPs; \
           if (( LIVE )); then wg show "$NAME" allowed-ips 2>/dev/null | tr ' \t' '\n\n' | grep -E '^[0-9.]+/[0-9]+$'; fi)
  is_taken() {
    local x=$1 r
    for r in "${TAKEN[@]}"; do (( x >= ${r% *} && x <= ${r#* } )) && return 0; done
    return 1
  }
  local CIP="" h
  if [[ -n $REQ_IP ]]; then
    [[ $REQ_IP == */32 ]] && REQ_IP=${REQ_IP%/32}
    valid_ip "$REQ_IP" || die "invalid client address: $REQ_IP (use e.g. ${SADDR%.*}.5)"
    h=$(ip2int "$REQ_IP")
    (( h > NS && h < NE )) || die "$REQ_IP is not a usable address in $NAME's subnet $(int2ip "$NS")/$SPRE"
    is_taken "$h" && die "$REQ_IP is already used on $NAME (server or another peer). Nothing was changed."
    CIP=$REQ_IP
  else
    for (( h = NS + 1; h < NE; h++ )); do
      if ! is_taken "$h"; then CIP=$(int2ip "$h"); break; fi
    done
    [[ -n $CIP ]] || die "no free address left in $NAME's subnet $(int2ip "$NS")/$SPRE"
  fi

  # ---- client public key: given, pasted, or generated here
  local SPUB GEN=1 all_keys
  SPUB=$(server_pubkey "$NAME") || true
  [[ -n $SPUB ]] || die "could not read $NAME's own public key (no PrivateKey in $CONF and no $NAME.pub)"
  all_keys=$( { for f in "$WG_DIR"/*.conf; do [[ -e $f ]] && conf_values "$f" PublicKey; done
               wg show all peers 2>/dev/null | awk '{print $2}'
               for f in "$WG_DIR"/*.conf; do [[ -e $f ]] && server_pubkey "$(basename "$f" .conf)"; done
             } 2>/dev/null | sort -u)
  key_ok() { # key -> 0, or prints why not
    if ! valid_pubkey "$1"; then echo "that is not a WireGuard public key (44 characters of base64 ending in =)"; return 1; fi
    if grep -qxF -- "$1" <<<"$all_keys"; then echo "that key is already used by a peer or interface on this server"; return 1; fi
  }
  local why
  if (( HAVE_K )); then
    why=$(key_ok "$KEY") || die "-k: $why. Nothing was changed."
    GEN=0
  elif (( ! ASSUME_YES )) && open_tty; then
    local tries
    for (( tries = 0; tries < 3; tries++ )); do
      ask_line "Paste the client's PUBLIC key, or press Enter to generate a key pair here:" || break
      [[ -z $LINE ]] && break
      if why=$(key_ok "$LINE"); then KEY=$LINE; GEN=0; break; fi
      echo "  $why. Try again, or press Enter to generate one." >&2
    done
    (( tries < 3 )) || die "no valid public key given. Nothing was changed."
  fi

  # ---- endpoint and DNS
  ENDPOINT_NOTE="this server's public address"
  local EHOST EPORT
  if (( HAVE_E )); then
    [[ -n $ENDPOINT ]] || die "-e needs a host name or IP"
    ENDPOINT_NOTE="given with -e"
    if [[ $ENDPOINT =~ ^\[(.+)\]:([0-9]+)$ ]]; then EHOST="[${BASH_REMATCH[1]}]"; EPORT=${BASH_REMATCH[2]}
    elif [[ $ENDPOINT =~ ^\[.+\]$ ]]; then EHOST=$ENDPOINT; EPORT=$SPORT
    elif [[ $ENDPOINT == *:*:* ]]; then EHOST="[$ENDPOINT]"; EPORT=$SPORT
    elif [[ $ENDPOINT == *:* ]]; then EHOST=${ENDPOINT%:*}; EPORT=${ENDPOINT##*:}
    else EHOST=$ENDPOINT; EPORT=$SPORT; fi
    [[ $EHOST =~ ^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.-]+)$ ]] || die "invalid endpoint host: $EHOST"
    [[ $EPORT =~ ^[0-9]+$ ]] && (( EPORT >= 1 && EPORT <= 65535 )) || die "invalid endpoint port: $EPORT"
  else
    detect_endpoint || die "could not detect this server's public IP. Give it with -e HOST. Nothing was changed."
    EPORT=$SPORT
  fi
  if (( HAVE_D )); then
    DNS=$(printf '%s' "$DNS" | tr -d ' ')
    [[ $DNS =~ ^[0-9A-Za-z.:]+(,[0-9A-Za-z.:]+)*$ ]] || die "invalid -d value: $DNS (e.g. 1.1.1.1,9.9.9.9)"
    DNS=${DNS//,/, }
  else
    DNS="1.1.1.1, 1.0.0.1"
  fi

  local QR=0 QR_NOTE
  if (( GEN )); then
    if command -v qrencode >/dev/null; then QR=1; QR_NOTE="shown below for the phone app"
    elif command -v apt-get >/dev/null; then QR=2; QR_NOTE="will install qrencode to show it (skipped if that fails)"
    else QR_NOTE="qrencode not installed: no QR code"; fi
  fi

  # ---- plan
  echo
  echo "Plan (add a client):"
  printf '  %-18s %s\n' "Server interface" "$NAME  ($SADDR, UDP $SPORT, $([[ $LIVE == 1 ]] && echo up || echo down))"
  printf '  %-18s %s\n' "Client name" "$CNAME"
  printf '  %-18s %s\n' "Client address" "$CIP/32"
  if (( GEN )); then
    printf '  %-18s %s\n' "Client keys" "new key pair generated on this server (the private key goes in the client file)"
  else
    printf '  %-18s %s\n' "Client keys" "your public key $KEY (the private key stays on your device)"
  fi
  printf '  %-18s %s\n' "Preshared key" "new, added on both sides (extra protection)"
  printf '  %-18s %s\n' "Endpoint" "$EHOST:$EPORT  ($ENDPOINT_NOTE)"
  printf '  %-18s %s\n' "Client DNS" "$DNS"
  printf '  %-18s %s\n' "Client traffic" "all IPv4 through the VPN (AllowedIPs = 0.0.0.0/0)"
  printf '  %-18s %s\n' "Server change" "append one [Peer] block to $CONF"
  if (( LIVE )); then
    printf '  %-18s %s\n' "" "and add it to the running $NAME (no restart, no dropped connections)"
  else
    printf '  %-18s %s\n' "" "$NAME is down: it takes effect when $NAME starts"
  fi
  printf '  %-18s %s\n' "New file" "$CFILE (mode 600)"
  (( GEN )) && printf '  %-18s %s\n' "QR code" "$QR_NOTE"
  [[ $ENDPOINT_NOTE == LOCAL* ]] && warn "the endpoint $EHOST is a private address. If clients connect over the internet, re-run with -e YOUR_PUBLIC_IP_OR_HOSTNAME."
  echo

  ask "Add this client?" n || { echo "Cancelled. Nothing was changed."; exit 0; }

  # ---- apply (from here on, failures undo what this run did)
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  STARTED=1
  umask 077

  local CPRIV="" PSK
  if (( GEN )); then
    CPRIV=$(wg genkey)
    KEY=$(wg pubkey <<<"$CPRIV")
  fi
  C_PUB=$KEY
  PSK=$(wg genpsk)
  valid_pubkey "$C_PUB" || die "wg produced an invalid key"

  [[ -d $WG_DIR/clients ]] || mkdir -m 700 "$WG_DIR/clients"
  [[ -d $CDIR ]] || mkdir -m 700 "$CDIR"

  local PRIV_LINE=${CPRIV:-"<paste the client's private key here>"}
  info "Writing $CFILE"
  new_file "$CFILE" 600 <<EOF
# WireGuard client "$CNAME" for server $NAME, made by wg-server-setup.sh on $(date '+%Y-%m-%d %H:%M')
[Interface]
PrivateKey = $PRIV_LINE
Address = $CIP/32
DNS = $DNS

[Peer]
PublicKey = $SPUB
PresharedKey = $PSK
Endpoint = $EHOST:$EPORT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

  info "Adding the peer to $CONF"
  CONF_SIZE=$(stat -c %s "$CONF")
  {
    if [[ -s $CONF && $(tail -c1 "$CONF" | od -An -c | tr -d ' ') != '\n' ]]; then echo; fi
    echo
    echo "# Client: $CNAME (added $(date '+%Y-%m-%d') by wg-server-setup.sh)"
    echo "[Peer]"
    echo "PublicKey = $C_PUB"
    echo "PresharedKey = $PSK"
    echo "AllowedIPs = $CIP/32"
  } >>"$CONF"

  if (( LIVE )); then
    info "Adding the peer to the running $NAME"
    PEER_LIVE=1
    wg set "$NAME" peer "$C_PUB" preshared-key <(printf '%s\n' "$PSK") allowed-ips "$CIP/32"
  fi
  DONE=1
  PSK=""

  echo
  echo "Done. Client $CNAME added to $NAME as $CIP."
  echo "  Client config:  $CFILE"
  if (( GEN )); then
    if (( QR == 2 )); then
      info "Installing qrencode"
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qrencode >/dev/null 2>&1 \
        || { apt-get update -qq >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qrencode >/dev/null 2>&1; } \
        || warn "could not install qrencode; no QR code. Copy the file instead."
      command -v qrencode >/dev/null && QR=1
    fi
    if (( QR == 1 )); then
      echo
      echo "Scan this with the WireGuard phone app (+ > Scan from QR code):"
      qrencode -t ansiutf8 <"$CFILE" || warn "qrencode failed; copy the file instead."
    fi
    echo
    echo "Copy $CFILE to the device, or scan the QR code."
    echo "It contains the client's private key: once the device is set up, delete it here:"
    echo "  sudo rm $CFILE"
  else
    echo
    echo "On the device, put its own private key in place of the PrivateKey placeholder:"
    echo "  sudo cat $CFILE"
  fi
  if (( ! LIVE )); then echo; echo "$NAME is down. Start it with: sudo systemctl start wg-quick@$NAME"; fi
}

# ---------------------------------------------------------------- main
main() {
  local REQ_PORT="" REQ_ADDR="" REQ_NAME="" REQ_CLIENT="" REQ_KEY="" REQ_ENDPOINT="" REQ_DNS="" opt
  local HAVE_C=0 HAVE_K=0 HAVE_E=0 HAVE_D=0
  ASSUME_YES=0

  while getopts ":p:i:n:c:k:e:d:yfh" opt; do
    case $opt in
      p) REQ_PORT=$OPTARG ;;
      i) REQ_ADDR=$OPTARG ;;
      n) REQ_NAME=$OPTARG ;;
      c) REQ_CLIENT=$OPTARG; HAVE_C=1 ;;
      k) REQ_KEY=$OPTARG; HAVE_K=1 ;;
      e) REQ_ENDPOINT=$OPTARG; HAVE_E=1 ;;
      d) REQ_DNS=$OPTARG; HAVE_D=1 ;;
      y) ASSUME_YES=1 ;;
      f) die "-f was removed: if ufw is active, the script now offers to add the firewall rules itself" ;;
      h) usage; exit 0 ;;
      :) die "option -$OPTARG needs a value (see -h)" ;;
      \?) die "unknown option -$OPTARG (see -h)" ;;
    esac
  done
  shift $((OPTIND - 1))
  [[ $# -eq 0 ]] || die "unexpected argument: $1 (see -h)"

  if (( HAVE_C )); then
    [[ -z $REQ_PORT ]] || die "-p is for server setup. With -c, set the endpoint port with -e HOST:PORT"
    [[ $EUID -eq 0 ]] || die "run as root, e.g. sudo $0 -c $REQ_CLIENT"
    add_client "$REQ_CLIENT" "$REQ_NAME" "$HAVE_K" "$REQ_KEY" "$REQ_ADDR" "$HAVE_E" "$REQ_ENDPOINT" "$HAVE_D" "$REQ_DNS"
    return
  fi
  (( HAVE_K || HAVE_E || HAVE_D )) && die "-k, -e and -d are only used with -c CLIENT (see -h)"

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
  echo "Add a client (repeat for each device):"
  echo "  sudo ./wg-server-setup.sh -c CLIENT_NAME -n $NAME"
}

[[ -n ${WG_SETUP_SOURCE_ONLY:-} ]] || main "$@"
