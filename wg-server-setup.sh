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
#   sudo ./wg-server-setup.sh -c CLIENT [-n IFACE] [-k PUBKEY] [-i IP] [-e HOST[:PORT]] [-d DNS] [-a CIDRS] [-P] [-y]
#   -c CLIENT     client name, e.g. laptop (must not exist on that interface)
#   -n IFACE      server interface to add it to (asked if there are several)
#   -k PUBKEY     the client's own public key (otherwise asked; Enter generates a key pair)
#   -i IP         client VPN address (default: next free one in the interface's subnet)
#   -e HOST       endpoint the client connects to (default: this server's public IPv4)
#   -d DNS        DNS servers for the client (default: 1.1.1.1, 1.0.0.1; "none" to omit)
#   -a CIDRS      split tunnel: only these networks through the VPN (default: everything)
#   -P            also add a preshared key on both sides (default: none)
#
# List clients:   sudo ./wg-server-setup.sh -l
# Remove client:  sudo ./wg-server-setup.sh -r CLIENT [-n IFACE] [-y]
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
  : "${WG_DIR:?}" "${SYSCTL_DIR:?}"
  LOCK_FILE=${LOCK_FILE:-${WG_DIR%/*}/wgsetup.lock}
else
  WG_DIR=/etc/wireguard
  SYSCTL_DIR=/etc/sysctl.d
  LOCK_FILE=/run/wg-server-setup.lock
fi

die()  { echo "ERROR: $*" >&2; exit 1; }
# Root is required, except in test mode (WG_SETUP_TEST): the tests use fake
# tools and temporary folders and never touch the real system.
is_root() { [[ -n ${WG_SETUP_TEST:-} || $EUID -eq 0 ]]; }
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
  sudo ./wg-server-setup.sh -c CLIENT [-n IFACE] [-k PUBKEY] [-i IP] [-e HOST[:PORT]] [-d DNS] [-a CIDRS] [-P] [-y]
  -c CLIENT     client name, e.g. laptop (must not exist on that interface)
  -n IFACE      server interface to add it to (asked if there are several)
  -k PUBKEY     the client's own public key (otherwise asked; Enter generates a key pair)
  -i IP         client VPN address (default: next free one in the interface's subnet)
  -e HOST       endpoint the client connects to (default: this server's public IPv4)
  -d DNS        DNS servers for the client (default: 1.1.1.1, 1.0.0.1; "none" for no DNS line)
  -a CIDRS      split tunnel: only these networks go through the VPN, e.g. 10.8.0.0/24
                (default: everything, 0.0.0.0/0 and ::/0)
  -P            also add a preshared key on both sides (extra protection;
                default: none, since not every client supports it)

List clients:   sudo ./wg-server-setup.sh -l
Remove client:  sudo ./wg-server-setup.sh -r CLIENT [-n IFACE] [-y]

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
UFW_PORT_ADDED=0; UFW_ROUTE_ADDED=0; UFW_NEW=0; UFW_FAILED=0
FWD_SET=0; FWD_PREV=""; NEW_TMP=""; RESTORE_FROM=""
SRV_LIST=(); SRV_ROWS=()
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

ufw_active() { command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi '^Status: active'; }
firewalld_active() { command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; }

# ipfwd_ok: forwarding is on now AND one of this script's own sysctl files
# (99-wireguard-*.conf) turns it on at boot. Other files are not trusted,
# because a later file can switch it off again.
ipfwd_ok() {
  [[ $(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0) == 1 ]] || return 1
  grep -lsE '^[[:space:]]*net\.ipv4\.ip_forward[[:space:]]*=[[:space:]]*1' "$SYSCTL_DIR"/99-wireguard-*.conf 2>/dev/null | grep -q .
}

# ufw_add ARGS... : runs ufw (English output, whatever the locale) and sets
# UFW_NEW=1 only if every rule it reports was newly added. If any part already
# existed, UFW_NEW=0, so a rollback never deletes a rule that was there before.
# ufw reports a part that existed as "Skipping ..." (same comment) or as
# "Rule updated" (it existed with another comment, which ufw replaced).
ufw_add() {
  local out existed=0
  out=$(LC_ALL=C ufw "$@" 2>&1) || true
  echo "$out"
  UFW_NEW=0
  if ! grep -qiE 'rule (added|updated)|skipping' <<<"$out"; then
    warn "ufw did not confirm this rule (ufw $*). Check 'sudo ufw status' and add it yourself if it is missing."
    UFW_FAILED=1
    return 0
  fi
  grep -qiE 'skipping|rule updated' <<<"$out" && existed=1
  if grep -q 'Rule added' <<<"$out" && (( ! existed )); then UFW_NEW=1; fi
  if grep -q 'Rule added' <<<"$out" && (( existed )); then
    warn "part of this rule already existed, so this run will not remove it if it fails later"
  fi
  if grep -qi 'rule updated' <<<"$out"; then
    warn "ufw changed the comment of an existing rule to the one above (ufw $*); the rule itself is unchanged"
  fi
  return 0
}

# ufw_port_allowed PORT: an IPv4 ALLOW (incoming) rule for PORT (udp or any
# protocol) from Anywhere exists. "(v6)" lines, ALLOW OUT and rules limited
# to some sources do not count.
ufw_port_allowed() {
  LC_ALL=C ufw status 2>/dev/null | grep -qE "^$1(/udp)?[[:space:]]+ALLOW( IN)?[[:space:]]+Anywhere([[:space:]]*\$|[[:space:]]+#)"
}

# ufw_route_allowed IFACE: a ufw route rule allows forwarding in on IFACE
ufw_route_allowed() {
  LC_ALL=C ufw status 2>/dev/null | grep -qE "ALLOW FWD[[:space:]].*[[:space:]]on $1([[:space:]]|\$)"
}

default_if() { ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}'; }

# take_lock: only one run at a time (two runs could pick the same address)
take_lock() {
  if ! command -v flock >/dev/null; then warn "flock not found; running without a lock"; return 0; fi
  { exec 9>"$LOCK_FILE"; } 2>/dev/null || die "could not open the lock file $LOCK_FILE"
  flock -n 9 || die "another run of this script is in progress (lock: $LOCK_FILE). Nothing was changed."
}

# ---------------------------------------------------------------- file creation
# new_file PATH [MODE]  (content on stdin). Never overwrites: the content is
# written to a temp file and hard-linked into place, which fails if PATH exists.
new_file() {
  local f=$1 mode=${2:-}
  NEW_TMP=$(mktemp "$(dirname "$f")/.wgsetup.XXXXXX")   # removed by cleanup if interrupted
  cat > "$NEW_TMP" || { rm -f "$NEW_TMP"; NEW_TMP=""; die "could not write $f"; }
  if ln "$NEW_TMP" "$f" 2>/dev/null; then
    rm -f "$NEW_TMP"; NEW_TMP=""
    [[ -n $mode ]] && chmod "$mode" "$f"
    CREATED+=("$f")
  else
    rm -f "$NEW_TMP"; NEW_TMP=""
    die "$f already exists; not overwriting it"
  fi
}

cleanup() {
  local rc=$? f
  trap - EXIT
  if [[ -n $NEW_TMP ]]; then rm -f -- "$NEW_TMP"; fi
  # the full config copy used by -r holds the server's private key: it must
  # never outlive the run, whatever the outcome (restored below first if needed)
  if [[ -n $RESTORE_FROM ]] && (( rc == 0 || ! STARTED || DONE )); then rm -f -- "$RESTORE_FROM"; fi
  if (( rc != 0 && STARTED && ! DONE )) && [[ $MODE == remove ]]; then
    set +e
    if [[ -n $RESTORE_FROM ]]; then
      echo "Removing the client failed. Putting $WG_DIR/$NAME.conf back as it was..." >&2
      cat -- "$RESTORE_FROM" >"$WG_DIR/$NAME.conf" && rm -f -- "$RESTORE_FROM" \
        || echo "Could not restore it automatically. The previous version is in $RESTORE_FROM; copy it back, then delete it." >&2
    fi
  elif (( rc != 0 && STARTED && ! DONE )) && [[ $MODE == client ]]; then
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
    if (( FWD_SET )) && [[ $FWD_PREV != 1 ]]; then sysctl -q -w "net.ipv4.ip_forward=${FWD_PREV:-0}" >/dev/null 2>&1; fi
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

# find_servers -> SRV_LIST (interface names) and SRV_ROWS (one line each) for
# every WireGuard server config in WG_DIR (has ListenPort and an IPv4 Address).
find_servers() {
  local f n a p st peers
  SRV_LIST=(); SRV_ROWS=()
  for f in "$WG_DIR"/*.conf; do
    [[ -e $f ]] || continue
    n=$(basename "$f" .conf)
    p=$(conf_values "$f" ListenPort | sed -n 1p)
    a=$(conf_values "$f" Address | grep -E '^[0-9.]+/[0-9]+$' | sed -n 1p || true)
    [[ -n $p && -n $a ]] || continue          # not a server config (or IPv6 only)
    st=down; ip link show "$n" >/dev/null 2>&1 && st=up
    peers=$(grep -ciE '^[[:space:]]*\[peer\]' "$f" || true)
    SRV_LIST+=("$n")
    SRV_ROWS+=("$(printf '%-8s %-18s UDP %-6s %-5s %s peer(s)' "$n" "$a" "$p" "$st" "$peers")")
  done
  (( ${#SRV_LIST[@]} )) || die "no WireGuard server is set up in $WG_DIR. Set one up first: sudo ./wg-server-setup.sh"
}

# choose_server REQ_IF PROMPT -> sets NAME to one of SRV_LIST: the requested
# one, the only one, or the one the user picks.
choose_server() {
  local req=$1 prompt=$2 n i tries
  NAME=""
  if [[ -n $req ]]; then
    for n in "${SRV_LIST[@]}"; do [[ $n == "$req" ]] && NAME=$n; done
    if [[ -z $NAME ]]; then
      echo "ERROR: $req is not one of these WireGuard server interfaces:" >&2
      printf '  %s\n' "${SRV_ROWS[@]}" >&2
      exit 1
    fi
    return 0
  fi
  if (( ${#SRV_LIST[@]} == 1 )); then NAME=${SRV_LIST[0]}; return 0; fi
  echo "This server has several WireGuard interfaces:" >&2
  for i in "${!SRV_ROWS[@]}"; do printf '  %d) %s\n' $((i + 1)) "${SRV_ROWS[$i]}" >&2; done
  (( ASSUME_YES )) && die "with -y, choose the interface with -n (e.g. -n ${SRV_LIST[0]}). Nothing was changed."
  for (( tries = 0; tries < 3; tries++ )); do
    ask_line "$prompt [1-${#SRV_LIST[@]} or name]" \
      || die "no terminal to ask which interface. Choose it with -n (e.g. -n ${SRV_LIST[0]}). Nothing was changed."
    if [[ $LINE =~ ^[0-9]+$ ]] && (( LINE >= 1 && LINE <= ${#SRV_LIST[@]} )); then NAME=${SRV_LIST[$((LINE - 1))]}; return 0; fi
    for n in "${SRV_LIST[@]}"; do [[ $n == "$LINE" ]] && NAME=$n; done
    [[ -n $NAME ]] && return 0
    echo "Not one of the listed interfaces." >&2
  done
  die "no interface chosen. Nothing was changed."
}

# peer_blocks CONF -> one line per [Peer]: FIRST LAST PUBKEY NAME ALLOWEDIPS
# FIRST includes the "# Client:" comment and one blank line just above it.
peer_blocks() {
  awk '
    { L[NR] = $0 }
    END {
      n = NR; i = 1
      while (i <= n) {
        if (L[i] !~ /^[ \t]*\[[Pp][Ee][Ee][Rr]\][ \t\r]*$/) { i++; continue }
        j = i + 1; while (j <= n && L[j] !~ /^[ \t]*\[/) j++
        e = j - 1; while (e > i && (L[e] ~ /^[ \t\r]*$/ || L[e] ~ /^[ \t]*#/)) e--
        key = "-"; ips = "-"; nm = "-"
        for (k = i + 1; k <= e; k++) {
          l = L[k]; sub(/#.*/, "", l)
          if (tolower(l) ~ /^[ \t]*publickey[ \t]*=/)  { sub(/^[^=]*=/, "", l); gsub(/[ \t\r]/, "", l); key = l }
          if (tolower(l) ~ /^[ \t]*allowedips[ \t]*=/) { sub(/^[^=]*=/, "", l); gsub(/[ \t\r]/, "", l); ips = l }
        }
        s = i
        while (s > 1 && L[s-1] ~ /^# Client: /) { s--; if (nm == "-") { nm = L[s]; sub(/^# Client: /, "", nm); sub(/ .*/, "", nm) } }
        if (s > 1 && L[s-1] ~ /^[ \t\r]*$/) s--
        print s, e, key, nm, (ips == "" ? "-" : ips)
        i = e + 1
      }
    }' "$1"
}

# client_name_of IFACE PUBKEY -> the client name from clients/IFACE/*.pub, if any
client_name_of() {
  local f
  for f in "$WG_DIR/clients/$1"/*.pub; do
    [[ -e $f ]] || continue
    if [[ $(head -1 "$f") == "$2" ]]; then basename "$f" .pub; return 0; fi
  done
  return 1
}

# Gateway suspensions encode the original stanza inside one comment.
# Decode only as data. Never output the stanza or the optional shared key.
suspended_clients() {
  local line block name key ip
  local -a fields
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == '# mcp-disabled '* ]] || continue
    block=$(printf '%s' "${line#\# mcp-disabled }" | base64 -d 2>/dev/null) || return 1
    mapfile -t fields <<<"$block"
    [[ ${fields[0]} =~ ^#\ Client:\ ([A-Za-z0-9][A-Za-z0-9_.-]{0,31})(\ \(added\ [0-9-]+\ by\ wg-server-setup\.sh\))?$ ]] || return 1
    name=${BASH_REMATCH[1]}
    [[ ${fields[1]-} == '[Peer]' && ${fields[2]-} == 'PublicKey = '* ]] || return 1
    key=${fields[2]#PublicKey = }
    valid_pubkey "$key" || return 1
    case ${#fields[@]} in
      4) ;;
      5) [[ ${fields[3]} =~ ^PresharedKey\ =\ [A-Za-z0-9+/]{43}=$ ]] || return 1 ;;
      *) return 1 ;;
    esac
    [[ ${fields[-1]} == 'AllowedIPs = '*/32 ]] || return 1
    ip=${fields[-1]#AllowedIPs = }; ip=${ip%/32}
    valid_ip "$ip" || return 1
    printf '%s %s %s\n' "$name" "$key" "$ip"
  done <"$1"
}

list_clients() {
  local n f first key nm ips hs now live st i
  command -v wg >/dev/null || die "WireGuard is not installed. Set up a server first: sudo ./wg-server-setup.sh"
  find_servers
  now=$(date +%s)
  for i in "${!SRV_LIST[@]}"; do
    n=${SRV_LIST[$i]}; f=$WG_DIR/$n.conf
    echo "${SRV_ROWS[$i]}"
    if ufw_active; then
      local lp la
      lp=$(conf_values "$f" ListenPort | sed -n 1p)
      la=$(conf_values "$f" Address | grep -E '^[0-9.]+/[0-9]+$' | sed -n 1p || true)
      ufw_port_allowed "$lp" || echo "    WARNING: ufw is active and does not allow UDP $lp: no client can connect (fix: sudo ufw allow $lp/udp)"
      if ! ufw_route_allowed "$n"; then
        cidr_range "$la"
        echo "    WARNING: ufw is active and has no route rule for $n: clients get no internet (fix: sudo ufw route allow in on $n out on $(default_if) from $(int2ip "$RS")/${la#*/})"
      fi
    fi
    live=""; ip link show "$n" >/dev/null 2>&1 && live=$(wg show "$n" latest-handshakes 2>/dev/null || true)
    local any=0
    while read -r first _ key nm ips; do
      [[ -n $first ]] || continue
      any=1
      if [[ $nm == - ]]; then nm=$(client_name_of "$n" "$key") || nm="(no name)"; fi
      hs=$(awk -v k="$key" '$1 == k {print $2}' <<<"$live")
      if [[ -z $live ]]; then st="-"
      elif [[ -z $hs || $hs == 0 ]]; then st="never connected"
      else st="last handshake $(( (now - hs) / 60 )) min ago"; fi
      local fl=""
      [[ -e $WG_DIR/clients/$n/$nm.conf ]] && fl="  (config file on server)"
      printf '    %-20s %-18s %-12s %s%s\n' "$nm" "$ips" "${key:0:10}..." "$st" "$fl"
    done < <(peer_blocks "$f")
    local suspended
    suspended=$(suspended_clients "$f") || die "invalid suspended client in $f"
    while read -r nm key ips; do
      [[ -n $nm ]] || continue
      any=1
      printf '    %-20s %-18s %-12s suspended (MCP)\n' "$nm" "$ips/32" "${key:0:10}..."
    done <<<"$suspended"
    (( any )) || echo "    (no clients)"
  done
}

# free_path BASE -> BASE, or BASE.2, BASE.3 ... whichever does not exist yet
free_path() {
  local p=$1 k=2
  while [[ -e $p ]]; do p="$1.$k"; k=$((k + 1)); done
  echo "$p"
}

remove_client() {
  local CNAME=$1 REQ_IF=$2 n f
  MODE=remove
  [[ $CNAME =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] || die "invalid client name: $CNAME"
  command -v wg >/dev/null || die "WireGuard is not installed, so there are no clients to remove."
  find_servers

  # interfaces that have this client: a "# Client: NAME" comment or clients/IFACE/NAME.pub
  local HAS=() HAS_ROWS=() i
  for i in "${!SRV_LIST[@]}"; do
    n=${SRV_LIST[$i]}
    if [[ -e $WG_DIR/clients/$n/$CNAME.pub ]] || peer_blocks "$WG_DIR/$n.conf" | awk -v c="$CNAME" '$4 == c {f=1} END {exit !f}'; then
      HAS+=("$n"); HAS_ROWS+=("${SRV_ROWS[$i]}")
    fi
  done
  if [[ -n $REQ_IF ]]; then
    choose_server "$REQ_IF" ""
  else
    (( ${#HAS[@]} )) || die "no client named $CNAME found on any interface (see -l). Nothing was changed."
    SRV_LIST=("${HAS[@]}"); SRV_ROWS=("${HAS_ROWS[@]}")
    choose_server "" "Remove $CNAME from which one?"
  fi

  local CONF=$WG_DIR/$NAME.conf CDIR=$WG_DIR/clients/$NAME
  local suspended
  suspended=$(suspended_clients "$CONF") || die "invalid suspended client in $CONF"
  if awk -v c="$CNAME" '$1==c {found=1} END {exit !found}' <<<"$suspended"; then
    die "client is suspended by MCP; resolve the suspension before removal"
  fi
  # the client's key: from its comment-tagged block, else from its .pub file
  local KEY="" FIRST="" LAST="" COUNT
  read -r FIRST LAST KEY < <(peer_blocks "$CONF" | awk -v c="$CNAME" '$4 == c {print $1, $2, $3; exit}') || true
  if [[ -z $KEY && -s $CDIR/$CNAME.pub ]]; then
    KEY=$(head -1 "$CDIR/$CNAME.pub")
    read -r FIRST LAST < <(peer_blocks "$CONF" | awk -v k="$KEY" '$3 == k {print $1, $2; exit}') || true
  fi
  [[ -n $KEY ]] || die "no client named $CNAME on $NAME (see -l). Nothing was changed."
  COUNT=$(peer_blocks "$CONF" | awk -v k="$KEY" '$3 == k' | wc -l)
  (( COUNT <= 1 )) || die "$CONF has $COUNT [Peer] blocks with this client's key; fix it by hand. Nothing was changed."
  local LIVE=0 INLIVE=0
  if ip link show "$NAME" >/dev/null 2>&1; then
    LIVE=1
    wg show "$NAME" peers 2>/dev/null | grep -qxF -- "$KEY" && INLIVE=1
  fi
  [[ -n $FIRST || $INLIVE == 1 ]] || die "client $CNAME's key is not in $CONF or in the running $NAME. Nothing to remove."

  local STAMP BK
  STAMP=$(date '+%Y%m%d-%H%M%S')
  BK=$(free_path "$WG_DIR/backups/$NAME.$CNAME.peer.$STAMP")

  echo
  echo "Plan (remove a client):"
  printf '  %-18s %s\n' "Server interface" "$NAME"
  printf '  %-18s %s\n' "Client" "$CNAME  (key ${KEY:0:10}...)"
  if [[ -n $FIRST ]]; then
    printf '  %-18s %s\n' "Server config" "remove its [Peer] block (lines $FIRST-$LAST) from $CONF"
    printf '  %-18s %s\n' "Backup" "$BK (just that block: the client's public key and preshared key, if any)"
  fi
  if (( INLIVE )); then printf '  %-18s %s\n' "Running $NAME" "remove the peer now (other clients stay connected)"; fi
  local DEL=()
  for f in "$CDIR/$CNAME.conf" "$CDIR/$CNAME.pub"; do [[ -e $f ]] && DEL+=("$f"); done
  if (( ${#DEL[@]} )); then printf '  %-18s %s\n' "Client files" "delete ${DEL[*]##*/} from $CDIR (a revoked key is useless)"; fi
  echo
  ask "Remove this client? Its device will no longer connect." n || { echo "Cancelled. Nothing was changed."; exit 0; }

  trap cleanup EXIT
  trap 'exit 130' INT TERM
  STARTED=1
  umask 077
  C_PUB=$KEY
  if [[ -n $FIRST ]]; then
    [[ -d $WG_DIR/backups ]] || mkdir -m 700 "$WG_DIR/backups"
    # a full copy, only until this run is done, to put the config back on failure
    NEW_TMP=$(mktemp "$WG_DIR/.wgsetup.XXXXXX")      # cleaned up if interrupted while copying
    cat -- "$CONF" >"$NEW_TMP"
    RESTORE_FROM=$NEW_TMP; NEW_TMP=""                 # only a complete copy is ever restored
    info "Saving the removed block to $BK"
    new_file "$BK" 600 < <(awk -v a="$FIRST" -v b="$LAST" 'NR >= a && NR <= b' "$CONF")
    CREATED=()                                    # keep the block backup even if a later step fails
    info "Removing the peer from $CONF"
    NEW_TMP=$(mktemp "$WG_DIR/.wgsetup.XXXXXX")
    awk -v a="$FIRST" -v b="$LAST" 'NR < a || NR > b' "$CONF" >"$NEW_TMP"
    chmod --reference="$CONF" "$NEW_TMP" 2>/dev/null || chmod 600 "$NEW_TMP"
    chown --reference="$CONF" "$NEW_TMP" 2>/dev/null || true
    mv -f -- "$NEW_TMP" "$CONF"; NEW_TMP=""
  fi
  if (( INLIVE )); then
    info "Removing the peer from the running $NAME"
    wg set "$NAME" peer "$KEY" remove
  fi
  DONE=1
  [[ -n $RESTORE_FROM ]] && rm -f -- "$RESTORE_FROM"
  for f in ${DEL[@]+"${DEL[@]}"}; do rm -f -- "$f" || warn "could not delete $f"; done

  echo
  echo "Done. Client $CNAME removed from $NAME."
  if [[ -n $FIRST ]]; then
    if grep -qi '^[[:space:]]*PresharedKey' "$BK"; then echo "  The removed block is in $BK (it holds the client's preshared key)."
    else echo "  The removed block is in $BK."; fi
    echo "  To undo: sudo bash -c 'cat $BK >> $CONF && wg syncconf $NAME <(wg-quick strip $NAME)'"
  fi
  if (( LIVE && ! INLIVE )); then echo "  (it was not in the running $NAME, so nothing changed there)"; fi
  if (( ! LIVE )); then echo "  $NAME is down; the change takes effect when it starts."; fi
}

add_client() {
  local CNAME=$1 REQ_IF=$2 HAVE_K=$3 KEY=$4 REQ_IP=$5 HAVE_E=$6 ENDPOINT=$7 HAVE_D=$8 DNS=$9 HAVE_A=${10} CALLOWED=${11} WITH_PSK=${12:-0}
  local f n i
  MODE=client

  [[ $CNAME =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] \
    || die "invalid client name: $CNAME (1-32 characters: letters, digits, _ . -; must start with a letter or digit)"
  command -v ip >/dev/null || die "the 'ip' command is required (package iproute2)"
  command -v wg >/dev/null || die "WireGuard is not installed. Set up a server first: sudo ./wg-server-setup.sh"

  # ---- which server interface
  find_servers
  choose_server "$REQ_IF" "Add the client to which one?"

  local CONF=$WG_DIR/$NAME.conf CDIR=$WG_DIR/clients/$NAME
  local SADDR SPORT LIVE=0
  SADDR=$(conf_values "$CONF" Address | grep -E '^[0-9.]+/[0-9]+$' | sed -n 1p || true)
  SPORT=$(conf_values "$CONF" ListenPort | sed -n 1p)
  ip link show "$NAME" >/dev/null 2>&1 && LIVE=1

  # ---- duplicate name (the .pub file outlives the .conf, which users delete)
  local CFILE=$CDIR/$CNAME.conf PFILE=$CDIR/$CNAME.pub
  [[ ! -e $CFILE && ! -e $PFILE ]] || die "a client named $CNAME already exists on $NAME ($CDIR/$CNAME.*). Pick another name. Nothing was changed."
  grep -qE "^# Client: $(printf '%s' "$CNAME" | sed 's/[.]/\\./g')( |$)" "$CONF" \
    && die "a client named $CNAME is already in $CONF. Pick another name. Nothing was changed."

  # ---- client address: every address taken in this interface's subnet
  local SPRE=${SADDR#*/} NS NE
  cidr_range "$SADDR"; NS=$RS; NE=$RE
  local TAKEN=() v
  local suspended nm pub addr suspended_keys=""
  for f in "$WG_DIR"/*.conf; do
    [[ -f $f ]] || continue
    suspended=$(suspended_clients "$f") || die "invalid suspended client in $f"
    while read -r nm pub addr; do
      [[ -n $nm ]] || continue
      suspended_keys+="$pub"$'\n'
      [[ $f == "$CONF" ]] || continue
      [[ $nm != "$CNAME" ]] || die "client $CNAME is suspended by MCP"
      TAKEN+=("$(ip2int "$addr") $(ip2int "$addr")")
    done <<<"$suspended"
  done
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
  all_keys=$( { printf '%s\n' "$suspended_keys"; for f in "$WG_DIR"/*.conf; do [[ -e $f ]] && conf_values "$f" PublicKey; done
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
  [[ ${DNS,,} == none ]] && DNS=""
  if (( HAVE_A )); then
    CALLOWED=$(printf '%s' "$CALLOWED" | tr -d ' ')
    [[ $CALLOWED =~ ^[0-9A-Fa-f.:]+/[0-9]+(,[0-9A-Fa-f.:]+/[0-9]+)*$ ]] \
      || die "invalid -a value: $CALLOWED (e.g. 10.8.0.0/24,192.168.1.0/24)"
    CALLOWED=${CALLOWED//,/, }
  else
    CALLOWED="0.0.0.0/0, ::/0"
  fi
  if [[ $ENDPOINT_NOTE == LOCAL* ]] && (( ASSUME_YES )); then
    die "could not detect this server's public IP (only the private $EHOST). With -y, give the endpoint with -e HOST. Nothing was changed."
  fi
  local SAVECFG=0
  conf_values "$CONF" SaveConfig | grep -qix true && SAVECFG=1
  local FWD_WARN=0 CLIENT_FIREWALL=${13:-1}
  if (( CLIENT_FIREWALL )) && ! grep -qiE '^[[:space:]]*Post(Up|Down)[[:space:]]*=.*FORWARD' "$CONF" && ! ufw_active \
     && iptables -S FORWARD 2>/dev/null | grep -qx -- '-P FORWARD DROP'; then FWD_WARN=1; fi
  # ufw enabled after this interface was set up: its rules are missing (R3-2)
  local MISS_P=0 MISS_R=0 UFW_FIX=0 CSUB
  CSUB="$(int2ip "$NS")/$SPRE"
  if (( CLIENT_FIREWALL )) && ufw_active; then
    ufw_port_allowed "$SPORT" || MISS_P=1
    ufw_route_allowed "$NAME" || MISS_R=1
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
  if (( WITH_PSK )); then
    printf '  %-18s %s\n' "Preshared key" "new, added on both sides (-P)"
  else
    printf '  %-18s %s\n' "Preshared key" "none (add -P for one)"
  fi
  printf '  %-18s %s\n' "Endpoint" "$EHOST:$EPORT  ($ENDPOINT_NOTE)"
  printf '  %-18s %s\n' "Client DNS" "${DNS:-none (-d none)}"
  if (( HAVE_A )); then
    printf '  %-18s %s\n' "Client traffic" "only $CALLOWED through the VPN (split tunnel)"
  else
    printf '  %-18s %s\n' "Client traffic" "everything through the VPN (AllowedIPs = 0.0.0.0/0, ::/0; IPv6 is blocked, not leaked)"
  fi
  printf '  %-18s %s\n' "Server change" "append one [Peer] block to $CONF"
  if (( LIVE )); then
    printf '  %-18s %s\n' "" "and add it to the running $NAME (no restart, no dropped connections)"
  else
    printf '  %-18s %s\n' "" "$NAME is down: it takes effect when $NAME starts"
  fi
  printf '  %-18s %s\n' "New files" "$CFILE (mode 600) and $CNAME.pub"
  (( GEN )) && printf '  %-18s %s\n' "QR code" "$QR_NOTE"
  if (( SAVECFG )); then warn "$CONF has SaveConfig = true: wg-quick rewrites it when $NAME stops and drops the '# Client:' name comments. Names stay tracked in $CDIR."; fi
  if (( MISS_P || MISS_R )); then
    warn "ufw is active but $NAME's rules are missing, so this VPN does not work (no handshake, or no internet):"
    (( MISS_P )) && echo "  ufw allow $SPORT/udp" >&2
    (( MISS_R )) && echo "  ufw route allow in on $NAME out on $(default_if) from $CSUB" >&2
  fi
  if (( FWD_WARN )); then warn "the FORWARD policy is DROP and $CONF has no FORWARD rules: clients may connect but get no internet. Servers set up by the current script version include these rules."; fi
  [[ $ENDPOINT_NOTE == LOCAL* ]] && warn "the endpoint $EHOST is a private address. If clients connect over the internet, re-run with -e YOUR_PUBLIC_IP_OR_HOSTNAME."
  echo

  ask "Add this client?" n || { echo "Cancelled. Nothing was changed."; exit 0; }
  if (( MISS_P || MISS_R )); then
    if ask "Also add the missing ufw rules?" y; then UFW_FIX=1
    else warn "Not adding them. $NAME will not work until they exist."; fi
  fi

  # ---- apply (from here on, failures undo what this run did)
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  STARTED=1
  umask 077

  local CPRIV="" PSK PSK_LINE="-"
  if (( GEN )); then
    CPRIV=$(wg genkey)
    KEY=$(wg pubkey <<<"$CPRIV")
  fi
  C_PUB=$KEY
  PSK=""
  (( WITH_PSK )) && PSK=$(wg genpsk)
  valid_pubkey "$C_PUB" || die "wg produced an invalid key"

  [[ -d $WG_DIR/clients ]] || mkdir -m 700 "$WG_DIR/clients"
  [[ -d $CDIR ]] || mkdir -m 700 "$CDIR"

  local PRIV_LINE=${CPRIV:-"<paste the client's private key here>"} DNS_LINE="-"
  [[ -n $DNS ]] && DNS_LINE="DNS = $DNS"
  [[ -n $PSK ]] && PSK_LINE="PresharedKey = $PSK"
  info "Writing $CFILE"
  new_file "$PFILE" 600 <<<"$C_PUB"
  # optional lines that are not used are "-" and dropped, so no blank lines are left
  # (process substitution, not a pipe: new_file must run in this shell so the
  # rollback knows about the file)
  new_file "$CFILE" 600 < <(grep -vx -- '-' <<EOF
# WireGuard client "$CNAME" for server $NAME, made by wg-server-setup.sh on $(date '+%Y-%m-%d %H:%M')
[Interface]
PrivateKey = $PRIV_LINE
Address = $CIP/32
$DNS_LINE

[Peer]
PublicKey = $SPUB
$PSK_LINE
Endpoint = $EHOST:$EPORT
AllowedIPs = $CALLOWED
PersistentKeepalive = 25
EOF
)

  info "Adding the peer to $CONF"
  CONF_SIZE=$(stat -c %s "$CONF")
  {
    if [[ -s $CONF && $(tail -c1 "$CONF" | od -An -c | tr -d ' ') != '\n' ]]; then echo; fi
    echo
    echo "# Client: $CNAME (added $(date '+%Y-%m-%d') by wg-server-setup.sh)"
    echo "[Peer]"
    echo "PublicKey = $C_PUB"
    [[ -n $PSK ]] && echo "PresharedKey = $PSK"
    echo "AllowedIPs = $CIP/32"
  } >>"$CONF"

  if (( LIVE )); then
    info "Adding the peer to the running $NAME"
    PEER_LIVE=1
    if [[ -n $PSK ]]; then
      wg set "$NAME" peer "$C_PUB" preshared-key <(printf '%s\n' "$PSK") allowed-ips "$CIP/32"
    else
      wg set "$NAME" peer "$C_PUB" allowed-ips "$CIP/32"
    fi
  fi
  DONE=1
  PSK=""
  if (( UFW_FIX )); then                       # after the client is in: a ufw problem only warns
    info "Adding the missing ufw rules"
    (( MISS_P )) && ufw_add allow "$SPORT/udp" comment "wireguard $NAME"
    if (( MISS_R )); then
      local oif
      oif=$(default_if)
      if [[ -n $oif ]]; then ufw_add route allow in on "$NAME" out on "$oif" from "$CSUB" comment "wireguard $NAME"
      else warn "no default interface found; add the route rule yourself"; fi
    fi
  fi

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
    echo "It contains the client's private key. The server does not need it."
    if (( ! ASSUME_YES )) && ask "Delete it from the server now? Only after the device is set up" n; then
      rm -f -- "$CFILE" && echo "Deleted $CFILE."
    else
      echo "Delete it once the device is set up:  sudo rm $CFILE"
    fi
  else
    echo
    echo "On the device, put its own private key in place of the PrivateKey placeholder:"
    echo "  sudo cat $CFILE"
  fi
  if [[ -n $DNS ]]; then echo; echo "Linux clients need resolvconf or systemd-resolved for the DNS line (or re-create with -d none)."; fi
  if (( ! LIVE )); then echo; echo "$NAME is down. Start it with: sudo systemctl start wg-quick@$NAME"; fi
}

# ---------------------------------------------------------------- main
# Restricted source-only entry point. One operation per process. Callers
# holding the CLI lock may pass its open descriptor to keep a transaction
# locked across validation, mutation and verification.
gateway_client() (
  [[ ${WG_SETUP_SOURCE_ONLY:-} == 1 && $# -ge 3 ]] || die "expected lock descriptor, interface and action"
  is_root || die "root required"
  local fd=$1 iface=$2 action=$3
  shift 3
  [[ $iface =~ ^wg[0-9]{1,2}$ && -f $WG_DIR/$iface.conf ]] || die "invalid server interface"
  command -v flock >/dev/null || die "flock required"
  if [[ $fd == - ]]; then
    take_lock
  else
    [[ $fd =~ ^[0-9]+$ && /proc/self/fd/$fd -ef $LOCK_FILE ]] || die "incorrect lock descriptor"
    flock -n "$fd" || die "lock unavailable"
  fi
  ASSUME_YES=1
  case $action in
    inventory)
      [[ $# == 0 ]] || die "inventory takes no arguments"
      peer_blocks "$WG_DIR/$iface.conf" ;;
    add)
      [[ $# == 4 && -n $2 && -n $3 && -n $4 ]] || die "expected name, public key, IP and endpoint"
      add_client "$1" "$iface" 1 "$2" "$3" 1 "$4" 0 "" 0 "" 0 0 >/dev/null ;;
    remove)
      [[ $# == 1 ]] || die "expected name"
      remove_client "$1" "$iface" >/dev/null ;;
    *) die "unsupported client operation" ;;
  esac
)

main() {
  local REQ_PORT="" REQ_ADDR="" REQ_NAME="" REQ_CLIENT="" REQ_KEY="" REQ_ENDPOINT="" REQ_DNS="" opt
  local HAVE_C=0 HAVE_K=0 HAVE_E=0 HAVE_D=0 HAVE_A=0 REQ_ALLOWED="" WITH_PSK=0 DO_LIST=0 REQ_REMOVE="" HAVE_R=0
  ASSUME_YES=0

  while getopts ":p:i:n:c:k:e:d:a:r:lPyfh" opt; do
    case $opt in
      p) REQ_PORT=$OPTARG ;;
      i) REQ_ADDR=$OPTARG ;;
      n) REQ_NAME=$OPTARG ;;
      c) REQ_CLIENT=$OPTARG; HAVE_C=1 ;;
      k) REQ_KEY=$OPTARG; HAVE_K=1 ;;
      e) REQ_ENDPOINT=$OPTARG; HAVE_E=1 ;;
      d) REQ_DNS=$OPTARG; HAVE_D=1 ;;
      a) REQ_ALLOWED=$OPTARG; HAVE_A=1 ;;
      P) WITH_PSK=1 ;;
      l) DO_LIST=1 ;;
      r) REQ_REMOVE=$OPTARG; HAVE_R=1 ;;
      y) ASSUME_YES=1 ;;
      f) die "-f was removed: if ufw is active, the script now offers to add the firewall rules itself" ;;
      h) usage; exit 0 ;;
      :) die "option -$OPTARG needs a value (see -h)" ;;
      \?) die "unknown option -$OPTARG (see -h)" ;;
    esac
  done
  shift $((OPTIND - 1))
  [[ $# -eq 0 ]] || die "unexpected argument: $1 (see -h)"

  (( HAVE_C + HAVE_R + DO_LIST <= 1 )) || die "use only one of -c, -r and -l at a time (see -h)"
  if (( ! HAVE_C )) && (( HAVE_K || HAVE_E || HAVE_D || HAVE_A || WITH_PSK )); then
    die "-k, -e, -d, -a and -P are only used with -c CLIENT (see -h)"
  fi
  if (( DO_LIST )); then
    [[ -z $REQ_PORT$REQ_ADDR$REQ_NAME ]] || die "-l takes no other options (see -h)"
    is_root || die "run as root, e.g. sudo $0 -l"
    list_clients
    return
  fi
  if (( HAVE_R )); then
    [[ -z $REQ_PORT$REQ_ADDR ]] || die "-r only takes -n and -y (see -h)"
    is_root || die "run as root, e.g. sudo $0 -r $REQ_REMOVE"
    take_lock
    remove_client "$REQ_REMOVE" "$REQ_NAME"
    return
  fi
  if (( HAVE_C )); then
    [[ -z $REQ_PORT ]] || die "-p is for server setup. With -c, set the endpoint port with -e HOST:PORT"
    is_root || die "run as root, e.g. sudo $0 -c $REQ_CLIENT"
    take_lock
    add_client "$REQ_CLIENT" "$REQ_NAME" "$HAVE_K" "$REQ_KEY" "$REQ_ADDR" "$HAVE_E" "$REQ_ENDPOINT" "$HAVE_D" "$REQ_DNS" "$HAVE_A" "$REQ_ALLOWED" "$WITH_PSK"
    return
  fi

  is_root || die "run as root, e.g. sudo $0"
  take_lock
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
  else pers_note="will create $SYSCTL_DIR/99-wireguard-$NAME.conf (so it stays on after reboot) and turn it on"; fi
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
  printf '  %-20s %s\n' "NAT + forwarding" "MASQUERADE for $SUBNET, in the config's PostUp/PostDown (only while $NAME is up)."
  printf '  %-20s %s\n' "" "When ufw is not active, also FORWARD accept rules for $NAME (works even if the"
  printf '  %-20s %s\n' "" "FORWARD policy is DROP). With ufw active, ufw decides. Only tagged rules are removed."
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
    FWD_PREV=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)
    FWD_SET=1
    sysctl -q -w net.ipv4.ip_forward=1
  fi

  # Firewall hooks. FORWARD rules are decided each time the interface starts:
  # none while ufw is active (its route rule is in charge, and ufw's output is
  # read with LC_ALL=C), otherwise accept traffic from the VPN and its replies.
  # Not tied to any outbound interface name. Every rule carries the comment
  # "wg-server-setup NAME", and PostDown deletes only exact rules with that
  # comment, so rules someone else added are never touched.
  # No "#" allowed: wg-quick treats it as the start of a comment.
  local TAG="-m comment --comment wg-server-setup-%i"
  local F1="FORWARD -i %i $TAG -j ACCEPT"
  local F2="FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED $TAG -j ACCEPT"
  local NAT="POSTROUTING -s $SUBNET ! -d $SUBNET $TAG -j MASQUERADE"
  local FWD_UP NAT_UP FWD_DOWN NAT_DOWN
  FWD_UP="LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active' || { iptables -C $F1 2>/dev/null || iptables -I $F1; iptables -C $F2 2>/dev/null || iptables -I $F2; }"
  NAT_UP="iptables -t nat -C $NAT 2>/dev/null || iptables -t nat -A $NAT"
  FWD_DOWN="iptables -D $F1 2>/dev/null; iptables -D $F2 2>/dev/null; true"
  NAT_DOWN="iptables -t nat -D $NAT 2>/dev/null || true"

  info "Writing $WG_DIR/$NAME.conf"
  new_file "$WG_DIR/$NAME.conf" <<EOF
# Generated by wg-server-setup.sh. Add clients with: wg-server-setup.sh -c NAME -n $NAME
[Interface]
Address = $ADDR
ListenPort = $PORT
PrivateKey = $priv
PostUp = $FWD_UP
PostUp = $NAT_UP
PostDown = $FWD_DOWN
PostDown = $NAT_DOWN
EOF
  priv=""

  if (( FW_ADD )); then
    info "Adding ufw rules"
    if ufw_port_allowed "$PORT"; then
      echo "UDP $PORT is already allowed by an existing ufw rule; leaving that rule as it is."
    else
      ufw_add allow "$PORT/udp" comment "wireguard $NAME"; UFW_PORT_ADDED=$UFW_NEW
    fi
    ufw_add route allow in on "$NAME" out on "$OUT_IF" from "$SUBNET" comment "wireguard $NAME"; UFW_ROUTE_ADDED=$UFW_NEW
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
  if (( UFW_FAILED )); then
    echo "  Firewall:       ufw reported a problem (see the warning above). Check: sudo ufw status"
  elif (( ! FW_ADD )); then
    echo "  Firewall:       no rules were added by this script. Open UDP $PORT (and any cloud firewall) yourself."
  else
    echo "  Firewall:       ufw rules added. If this server is behind a cloud firewall, open UDP $PORT there too."
  fi
  echo
  echo "Add a client (repeat for each device):"
  echo "  sudo ./wg-server-setup.sh -c CLIENT_NAME -n $NAME"
}

[[ -n ${WG_SETUP_SOURCE_ONLY:-} ]] || main "$@"
