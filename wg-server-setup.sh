#!/usr/bin/env bash
# WireGuard server setup for Ubuntu/Debian.
#
# Usage: sudo ./wg-server-setup.sh [-p PORT] [-i ADDRESS[/PREFIX]] [-f] [-h]
#   -p PORT   UDP listen port            (default: 51820)
#   -i ADDR   server VPN address         (default: 10.8.0.1/24)
#   -f        also add ufw firewall rules (default: no firewall changes)
#   -h        show this help
#
# Options can be given in any order. Never overwrites existing config:
# if /etc/wireguard/wg0.conf already exists (or wg0 is up), it stops.

set -euo pipefail

WG_DIR=/etc/wireguard
WG_IF=wg0
WG_CONF="$WG_DIR/$WG_IF.conf"
PORT=51820
ADDR="10.8.0.1/24"
FIREWALL=0

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }
info() { echo "==> $*"; }

usage() {
  cat <<'EOF'
Usage: sudo ./wg-server-setup.sh [-p PORT] [-i ADDRESS[/PREFIX]] [-f] [-h]
  -p PORT   UDP listen port            (default: 51820)
  -i ADDR   server VPN address         (default: 10.8.0.1/24)
  -f        also add ufw firewall rules (default: no firewall changes)
  -h        show this help
EOF
}

# ---- argument parsing (getopts accepts options in any order) ----
while getopts ":p:i:fh" opt; do
  case $opt in
    p) PORT=$OPTARG ;;
    i) ADDR=$OPTARG ;;
    f) FIREWALL=1 ;;
    h) usage; exit 0 ;;
    :) die "option -$OPTARG needs a value (see -h)" ;;
    \?) die "unknown option -$OPTARG (see -h)" ;;
  esac
done
shift $((OPTIND - 1))
[[ $# -eq 0 ]] || die "unexpected argument: $1 (see -h)"

# ---- validation ----
[[ $EUID -eq 0 ]] || die "run as root, e.g. sudo $0"
command -v apt-get >/dev/null || die "this script needs apt (Ubuntu/Debian)"

[[ $PORT =~ ^[0-9]+$ ]] && (( PORT >= 1 && PORT <= 65535 )) \
  || die "invalid port: $PORT"

[[ $ADDR == */* ]] || ADDR="$ADDR/24"
ip_re='^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$'
[[ $ADDR =~ $ip_re ]] || die "invalid address: $ADDR"
for o in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
  (( o <= 255 )) || die "invalid address: $ADDR"
done
(( BASH_REMATCH[5] >= 8 && BASH_REMATCH[5] <= 30 )) || die "prefix must be between /8 and /30"

# ---- refuse to touch an existing setup ----
if [[ -e $WG_CONF ]]; then
  die "$WG_CONF already exists. Nothing was changed. Remove it yourself if you want a fresh setup."
fi
if ip link show "$WG_IF" &>/dev/null; then
  die "interface $WG_IF is already up. Nothing was changed."
fi

# ---- detect the outbound interface (e.g. eth0, ens3) ----
OUT_IF=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
[[ -n $OUT_IF ]] || die "could not detect the default network interface"
info "Outbound interface: $OUT_IF"

# ---- install packages if missing ----
export DEBIAN_FRONTEND=noninteractive
if ! command -v wg >/dev/null; then
  info "Installing wireguard"
  apt-get update -qq
  apt-get install -y -qq wireguard
fi

# ---- keys (existing server.key is reused, never overwritten) ----
install -d -m 700 "$WG_DIR"
umask 077
if [[ -e $WG_DIR/server.key ]]; then
  info "Reusing existing server key"
else
  info "Generating server key"
  wg genkey > "$WG_DIR/server.key"
fi
wg pubkey < "$WG_DIR/server.key" > "$WG_DIR/server.pub"
chmod 600 "$WG_DIR/server.key"

# ---- IP forwarding (own drop-in file, existing sysctl.conf untouched) ----
info "Enabling IP forwarding"
echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/99-wireguard.conf
sysctl -q -p /etc/sysctl.d/99-wireguard.conf

# ---- write the config (noclobber: fails rather than overwrite) ----
info "Writing $WG_CONF"
(
  set -C
  cat > "$WG_CONF" <<EOF
[Interface]
Address = $ADDR
ListenPort = $PORT
PrivateKey = $(cat "$WG_DIR/server.key")
PostUp = iptables -t nat -A POSTROUTING -o $OUT_IF -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -o $OUT_IF -j MASQUERADE
EOF
) || die "could not create $WG_CONF"
chmod 600 "$WG_CONF"

# ---- firewall (only with -f) ----
if (( FIREWALL )); then
  command -v ufw >/dev/null || apt-get install -y -qq ufw
  SSH_PORT=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}') || true
  SSH_PORT=${SSH_PORT:-22}
  info "Adding ufw rules: SSH $SSH_PORT/tcp, WireGuard $PORT/udp, forwarding wg0 -> $OUT_IF"
  ufw allow "$SSH_PORT/tcp" comment 'ssh'
  ufw allow "$PORT/udp" comment 'wireguard'
  ufw route allow in on "$WG_IF" out on "$OUT_IF"
  if ufw status | grep -q '^Status: active'; then
    info "ufw was already active; existing rules were kept"
  else
    warn "ufw was inactive and is now enabled. Make sure SSH on port $SSH_PORT is the one you use."
    ufw --force enable
  fi
else
  info "Skipping firewall rules (use -f to add them)"
fi

# ---- start on boot and now ----
info "Starting WireGuard"
systemctl enable --now "wg-quick@$WG_IF"

echo
echo "Done."
echo "  Interface:      $WG_IF ($ADDR, UDP $PORT)"
echo "  Server pubkey:  $(cat "$WG_DIR/server.pub")"
echo
echo "Next: add a [Peer] block to $WG_CONF for each client, with AllowedIPs = <client-ip>/32,"
echo "then apply it without dropping the tunnel:"
echo "  sudo wg syncconf $WG_IF <(sudo wg-quick strip $WG_IF)"
