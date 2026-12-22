#!/usr/bin/env bash
# Integration tests for wg-server-setup.sh on a REAL system: real WireGuard,
# iptables, ufw, systemd and traffic. Complements tests/run-tests.sh (which
# uses fakes and runs anywhere).
#
# DESTRUCTIVE: installs packages, creates WireGuard interfaces, enables ufw,
# changes iptables and sysctl. Run it only on a throwaway Debian/Ubuntu VM or
# a CI runner, as root:
#
#   sudo WG_INTEGRATION_DISPOSABLE=yes bash tests/integration.sh [path/to/wg-server-setup.sh]
#
# Expects a fresh system: no /etc/wireguard, ufw inactive (installed if
# missing). Docker is used if present (it sets the FORWARD policy to DROP);
# without Docker the FORWARD policy is set to DROP by hand.
#
# How clients are tested: a network namespace "cli" is joined to the server by
# a veth pair (192.168.77.1 <-> .2), so the client's only way to the internet
# is the WireGuard tunnel. A second namespace "lan2" (192.168.88.2) is a LAN on
# the server that is not behind the default interface.
#
# Not covered here (check by hand on a VM): a reboot, and a translated ufw.
set -u

[[ ${WG_INTEGRATION_DISPOSABLE:-} == yes ]] || {
  echo "Refusing to run: this test changes the firewall, sysctl and network of this machine."
  echo "Only on a throwaway VM or CI runner: sudo WG_INTEGRATION_DISPOSABLE=yes bash $0"
  exit 2
}
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 2; }

S=$(readlink -f "${1:-$(dirname "$0")/../wg-server-setup.sh}")
[[ -f $S ]] || { echo "Script not found: $S"; exit 2; }
WORK=${WG_INTEGRATION_WORK:-/var/tmp/wg-integration}
rm -rf "$WORK"; mkdir -p "$WORK"; cd "$WORK" || exit 2
W=/etc/wireguard
EP=192.168.77.1

PASS=0; FAIL=0; FAILED=()
ok()   { echo "PASS: $*"; PASS=$((PASS+1)); }
bad()  { echo "FAIL: $*"; FAIL=$((FAIL+1)); FAILED+=("$*"); }
t()    { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
tn()   { local d=$1; shift; if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi; }
hdr()  { echo; echo "================ $*"; }
note() { echo "NOTE: $*"; }
run()  { bash "$S" "$@"; }                       # the script under test
qrun() { bash "$S" "$@" >/dev/null 2>&1; }

# ---- client namespace helpers
cup()   { cp "$1" "$WORK/$2.conf"; chmod 600 "$WORK/$2.conf"; ip netns exec cli wg-quick up "$WORK/$2.conf" >/dev/null 2>&1; }
cdown() { ip netns exec cli wg-quick down "$WORK/$1.conf" >/dev/null 2>&1; }
cnet()  { ip netns exec cli timeout 8 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' 2>/dev/null; }
cping() { ip netns exec cli ping -c1 -W3 "$1" >/dev/null 2>&1; }
chs()   { sleep 3; ip netns exec cli wg show "$1" latest-handshakes 2>/dev/null | awk '$2>0' | grep -q .; }
# run the script on a pseudo-terminal, feeding answers (printf format)
pty()   { local ans=$1; shift; { printf "$ans"; sleep 15; } | script -qec "$*" /dev/null; }
# fake tools (prepended to PATH) to force failures
mkfake(){ mkdir -p "$WORK/f-$1"; printf '#!/bin/bash\n%s\n' "$2" >"$WORK/f-$1/$1"; chmod +x "$WORK/f-$1/$1"; }
mkfake systemctl '[[ $1 == enable ]] && { echo "fake systemctl failure" >&2; exit 1; }; exec "$(PATH=/usr/sbin:/usr/bin:/sbin:/bin command -v systemctl)" "$@"'
mkfake ufw       '[[ $1 == route && $2 == allow ]] && { echo "ERROR: fake ufw failure" >&2; exit 1; }; exec /usr/sbin/ufw "$@"'
mkdir -p "$WORK/f-wgset" "$WORK/f-wgrm"
printf '#!/bin/bash\n[[ $1 == set ]] && { echo "fake wg set failure" >&2; exit 1; }\nexec /usr/bin/wg "$@"\n' >"$WORK/f-wgset/wg"; chmod +x "$WORK/f-wgset/wg"
printf '#!/bin/bash\n[[ " $* " == *" remove "* ]] && { echo "fake wg remove failure" >&2; exit 1; }\nexec /usr/bin/wg "$@"\n' >"$WORK/f-wgrm/wg"; chmod +x "$WORK/f-wgrm/wg"
FSC="$WORK/f-systemctl"
ruleset() { iptables-save | grep -v '^#' | sed 's/\[[0-9:]*\]//'; }
# delete the IPv4 half of a ufw port rule, leaving only "(v6)"
v6only() { local n; n=$(ufw status numbered | grep -E "\] $1/udp +ALLOW" | grep -v v6 | sed 's/^\[ *\([0-9]*\)\].*/\1/'); ufw --force delete "$n" >/dev/null; }

hdr "0. environment"
export DEBIAN_FRONTEND=noninteractive
need=(); for c in ufw script iptables curl; do command -v $c >/dev/null || need+=($c); done
if (( ${#need[@]} )); then
  pk=(); for c in "${need[@]}"; do case $c in script) pk+=(util-linux);; *) pk+=($c);; esac; done
  apt-get update -qq && apt-get install -y -qq "${pk[@]}" >/dev/null
fi
[[ -e $W ]] && { echo "Not a fresh system: $W exists."; exit 2; }
ufw --force disable >/dev/null 2>&1
HAVE_DOCKER=0
command -v docker >/dev/null && systemctl start docker 2>/dev/null && HAVE_DOCKER=1
echo "FORWARD policy found: $(iptables -S FORWARD | head -1)"
if (( HAVE_DOCKER )); then
  echo "docker $(docker version -f '{{.Server.Version}}' 2>/dev/null), raw-table DOCKER rules: $(iptables -t raw -S 2>/dev/null | grep -c -i docker)"
fi
iptables -P FORWARD DROP          # the hard case (Docker usually sets it; force it everywhere)
OUT_IF=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
OUT_CIDR=$(ip -4 -o addr show dev "$OUT_IF" | awk '{print $4; exit}')
echo "default interface $OUT_IF ($OUT_CIDR), docker=$HAVE_DOCKER, $(. /etc/os-release; echo "$PRETTY_NAME"), kernel $(uname -r)"
for n in cli lan2; do ip netns del $n 2>/dev/null; done; ip link del vsrv 2>/dev/null; ip link del vl2s 2>/dev/null
ip netns add cli; ip link add vsrv type veth peer name vcli; ip link set vcli netns cli
ip addr add $EP/24 dev vsrv; ip link set vsrv up
ip netns exec cli ip addr add 192.168.77.2/24 dev vcli; ip netns exec cli ip link set vcli up; ip netns exec cli ip link set lo up
ip netns add lan2; ip link add vl2s type veth peer name vl2; ip link set vl2 netns lan2
ip addr add 192.168.88.1/24 dev vl2s; ip link set vl2s up
ip netns exec lan2 ip addr add 192.168.88.2/24 dev vl2; ip netns exec lan2 ip link set vl2 up; ip netns exec lan2 ip link set lo up
t "FORWARD policy is DROP" bash -c "iptables -S FORWARD | grep -qx -- '-P FORWARD DROP'"
tn "client namespace has no internet without the VPN" cnet

hdr "1. no terminal, no -y / Enter / EOF at the plan"
out=$(setsid bash "$S" </dev/null 2>&1); rc=$?
t "no terminal and no -y: refused" test $rc -ne 0
t "message mentions the terminal" grep -qi terminal <<<"$out"
pty '\n' bash "$S" >"$WORK/p-enter.log" 2>&1
t "Enter at the plan: cancelled" grep -q Cancelled "$WORK/p-enter.log"
pty '\004' bash "$S" >"$WORK/p-eof.log" 2>&1
t "EOF at the plan: cancelled" grep -q Cancelled "$WORK/p-eof.log"
t "nothing created, nothing installed" bash -c "test ! -e $W && ! command -v wg"

hdr "2. rollback on a fresh system (forwarding was off)"
(( HAVE_DOCKER )) && systemctl stop docker docker.socket
sysctl -qw net.ipv4.ip_forward=0
before=$(ruleset)
PATH="$FSC:$PATH" run -y >"$WORK/rb.log" 2>&1; rc=$?
t "failed setup exits non-zero" test $rc -ne 0
t "rollback announced" grep -q Undoing "$WORK/rb.log"
t "no wg0 files left" bash -c "! ls $W/wg0.* 2>/dev/null | grep -q ."
t "no temp files left" bash -c "! ls -a $W 2>/dev/null | grep -q wgsetup"
t "sysctl file removed" test ! -e /etc/sysctl.d/99-wireguard-wg0.conf
t "ip_forward back to 0" bash -c '[[ $(sysctl -n net.ipv4.ip_forward) == 0 ]]'
t "no wg0 interface, unit not enabled" bash -c '! ip link show wg0 && ! systemctl is-enabled wg-quick@wg0'
t "firewall rules identical to before" bash -c '[[ "$(iptables-save | grep -v "^#" | sed "s/\[[0-9:]*\]//")" == "$0" ]]' "$before"
(( HAVE_DOCKER )) && systemctl start docker; iptables -P FORWARD DROP

hdr "3. server setup (-y), ufw inactive"
run -y >"$WORK/setup-wg0.log" 2>&1; rc=$?
t "setup exits 0" test $rc -eq 0
t "wg0 up, unit enabled" bash -c 'ip link show wg0 && systemctl is-enabled wg-quick@wg0'
t "ip_forward 1 and persistent" bash -c '[[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] && test -f /etc/sysctl.d/99-wireguard-wg0.conf'
t "conf/key/pub mode 600" bash -c "[[ \$(stat -c %a $W/wg0.conf $W/wg0.key $W/wg0.pub | sort -u) == 600 ]]"
t "2 tagged FORWARD rules, 1 tagged NAT rule" bash -c "[[ \$(iptables -S FORWARD | grep -c wg-server-setup-wg0) == 2 && \$(iptables -t nat -S POSTROUTING | grep -c wg-server-setup-wg0) == 1 ]]"
t "hooks contain no '#'" bash -c "! grep -E '^Post(Up|Down)' $W/wg0.conf | grep -q '#'"

hdr "4. clients: traffic, IPv6, reachability, endpoint detection"
qrun -c phone -n wg0 -e $EP -d none -y; t "client add exits 0" test $? -eq 0
t "AllowedIPs = 0.0.0.0/0, ::/0" grep -qx 'AllowedIPs = 0.0.0.0/0, ::/0' $W/clients/wg0/phone.conf
t "no DNS line with -d none" bash -c "! grep -q '^DNS' $W/clients/wg0/phone.conf"
t ".pub written" test -s $W/clients/wg0/phone.pub
cp $W/clients/wg0/phone.conf "$WORK/phone.src"
cup "$WORK/phone.src" phone
t "client has internet through the tunnel (FORWARD DROP)" cnet
t "handshake recorded on the server" bash -c "wg show wg0 latest-handshakes | awk '\$2>0' | grep -q ."
t "client reaches a LAN on a non-default interface (README: any network)" cping 192.168.88.2
if (( HAVE_DOCKER )) && docker run -d --rm --name wgit busybox sh -c 'while true; do echo hi | nc -l -p 8080; done' >/dev/null 2>&1; then
  sleep 2; CIP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' wgit)
  # documented in the README: depends on the Docker version, so reported, not checked
  if ip netns exec cli timeout 5 bash -c "exec 3<>/dev/tcp/$CIP/8080" 2>/dev/null; then
    note "client CAN reach an unpublished container port ($CIP:8080) with docker $(docker version -f '{{.Server.Version}}')"
  else
    note "client cannot reach an unpublished container port ($CIP:8080) with docker $(docker version -f '{{.Server.Version}}')"
  fi
  docker rm -f wgit >/dev/null 2>&1
else note "Docker container check skipped"; fi
cdown phone
t "default: no preshared key on either side" bash -c "! grep -qi presharedkey $W/clients/wg0/phone.conf && wg show wg0 preshared-keys | grep -F \"\$(cat $W/clients/wg0/phone.pub)\" | grep -q '(none)'"
qrun -c strong -n wg0 -e $EP -d none -P -y; t "-P client add exits 0" test $? -eq 0
t "-P: preshared key in the client file and live on the server" bash -c "k=\$(sed -n 's/^PresharedKey = //p' $W/clients/wg0/strong.conf); [[ -n \$k ]] && wg show wg0 preshared-keys | grep -qF \"\$k\""
cp $W/clients/wg0/strong.conf "$WORK/strong.src"; cup "$WORK/strong.src" strong
t "-P client has internet through the tunnel" cnet; cdown strong
qrun -c auto -n wg0 -d none -y
note "auto-detected $(grep '^Endpoint' $W/clients/wg0/auto.conf 2>/dev/null)"
t "auto endpoint is not the local private address" bash -c "grep -q '^Endpoint' $W/clients/wg0/auto.conf && ! grep -q '${OUT_CIDR%/*}:' $W/clients/wg0/auto.conf"

hdr "5. hooks: restarts, stop, user rules survive"
systemctl restart wg-quick@wg0; systemctl restart wg-quick@wg0
t "no pile-up after 2 restarts" bash -c "[[ \$(iptables -S FORWARD | grep -c wg-server-setup-wg0) == 2 && \$(iptables -t nat -S POSTROUTING | grep -c wg-server-setup-wg0) == 1 ]]"
iptables -I FORWARD -i wg0 -j ACCEPT; iptables -t nat -A POSTROUTING -s 10.8.0.0/24 -o "$OUT_IF" -j MASQUERADE
systemctl stop wg-quick@wg0
t "stop removes the tagged rules" bash -c "! iptables-save | grep -q wg-server-setup-wg0"
t "user's identical but untagged FORWARD rule survives" iptables -C FORWARD -i wg0 -j ACCEPT
t "user's NAT rule survives" iptables -t nat -C POSTROUTING -s 10.8.0.0/24 -o "$OUT_IF" -j MASQUERADE
iptables -D FORWARD -i wg0 -j ACCEPT; iptables -t nat -D POSTROUTING -s 10.8.0.0/24 -o "$OUT_IF" -j MASQUERADE
systemctl start wg-quick@wg0; sleep 1
cup "$WORK/phone.src" phone; t "client works after restart" cnet; cdown phone

hdr "6. lock, -l"
( flock 9; sleep 10 ) 9>/run/wg-server-setup.lock & sleep 1
out=$(run -c locked -n wg0 -e $EP -y 2>&1)
t "second run refused while locked" grep -q 'another run' <<<"$out"
t "refused run created nothing" test ! -e $W/clients/wg0/locked.pub
wait
t "-l lists phone and auto" bash -c "out=\$(bash '$S' -l); grep -qE '^ +phone ' <<<\"\$out\" && grep -qE '^ +auto ' <<<\"\$out\""

hdr "7. interactive client add"
pty '\ny\ny\n' bash "$S" -c ia -n wg0 -e $EP -d none >"$WORK/ia.log" 2>&1
t "added interactively (generated key)" grep -q '^# Client: ia ' $W/wg0.conf
t "'delete now?' y: client .conf deleted, .pub kept" bash -c "test ! -e $W/clients/wg0/ia.conf && test -s $W/clients/wg0/ia.pub"
pty '\nn\n' bash "$S" -c ib -n wg0 -e $EP -d none >/dev/null 2>&1
t "n at 'Add this client?': nothing added" bash -c "! grep -q '^# Client: ib ' $W/wg0.conf && test ! -e $W/clients/wg0/ib.pub"

hdr "8. own key (-k), split tunnel (-a)"
priv=$(wg genkey); pub=$(wg pubkey <<<"$priv")
qrun -c own -n wg0 -k "$pub" -e $EP -d none -y; t "-k client exits 0" test $? -eq 0
t "placeholder instead of a private key" grep -q '<paste' $W/clients/wg0/own.conf
sed "s|^PrivateKey = .*|PrivateKey = $priv|" $W/clients/wg0/own.conf >"$WORK/own.src"
cup "$WORK/own.src" own; t "-k client has internet" cnet; cdown own
qrun -c split -n wg0 -a 10.8.0.0/24 -e $EP -d none -y
t "split AllowedIPs written" grep -qx 'AllowedIPs = 10.8.0.0/24' $W/clients/wg0/split.conf
cup $W/clients/wg0/split.conf split
t "split client reaches the server's VPN address" cping 10.8.0.1
tn "split client has no internet via the tunnel" cnet
cdown split

hdr "9. refusals create nothing"
tn "duplicate name" run -c phone -n wg0 -e $EP -y
tn "duplicate key" run -c dupkey -n wg0 -k "$pub" -e $EP -y
tn "taken client IP" run -c dupip -n wg0 -i 10.8.0.2 -e $EP -y
tn "IP outside the subnet" run -c outip -n wg0 -i 10.9.0.5 -e $EP -y
tn "invalid key" run -c badkey -n wg0 -k "notakey=" -e $EP -y
tn "bad endpoint host" run -c badhost -n wg0 -e 'bad host!' -y
tn "port in use" run -p 51820 -n wgx -y
tn "overlapping subnet" run -i 10.8.0.50/24 -n wgx -y
tn "existing interface name" run -n wg0 -y
tn "-k without -c" run -k "$pub" -y
out=$(run -i "$OUT_CIDR" -n wgx -y 2>&1); rc=$?
t "-i overlapping the server's own LAN refused, names $OUT_IF" bash -c "[[ $rc -ne 0 ]] && grep -q '$OUT_IF' <<<\"\$0\"" "$out"
t "refusals created nothing" bash -c "! ls $W/clients/wg0/ | grep -qE 'dupkey|dupip|outip|badkey|badhost' && test ! -e $W/wgx.conf"

hdr "10. failures roll back"
cp $W/wg0.conf "$WORK/wg0.before"; peers=$(wg show wg0 peers)
PATH="$WORK/f-wgset:$PATH" run -c f1 -n wg0 -e $EP -d none -y >/dev/null 2>&1; rc=$?
t "client add with failing 'wg set': non-zero" test $rc -ne 0
t "  wg0.conf byte-identical, no client files" bash -c "cmp -s $W/wg0.conf $WORK/wg0.before && test ! -e $W/clients/wg0/f1.pub && test ! -e $W/clients/wg0/f1.conf"
t "  live peers unchanged" bash -c '[[ "$(wg show wg0 peers)" == "$0" ]]' "$peers"
PATH="$WORK/f-wgrm:$PATH" run -r own -y >/dev/null 2>&1; rc=$?
t "remove with failing live removal: non-zero" test $rc -ne 0
t "  config restored byte-identical, own.pub kept" bash -c "cmp -s $W/wg0.conf $WORK/wg0.before && test -e $W/clients/wg0/own.pub"
t "  no temp copy (holds the server key) left" bash -c "! ls -a $W | grep -q wgsetup"

hdr "11. remove, backup, undo"
cup "$WORK/phone.src" phone
PPUB=$(cat $W/clients/wg0/phone.pub)
run -r phone -y >"$WORK/rm.log" 2>&1; t "-r exits 0" test $? -eq 0
t "peer gone live and from wg0.conf" bash -c "! wg show wg0 peers | grep -qxF '$PPUB' && ! grep -qF '$PPUB' $W/wg0.conf"
t "client files deleted" bash -c "test ! -e $W/clients/wg0/phone.conf && test ! -e $W/clients/wg0/phone.pub"
BK=$(ls $W/backups/wg0.phone.peer.* 2>/dev/null | head -1)
t "block backup exists, without any private key" bash -c "test -n '$BK' && ! grep -qi privatekey '$BK'"
tn "removed client lost internet" cnet
undo=$(grep -o "sudo bash -c '.*'" "$WORK/rm.log" | sed 's/^sudo //')
eval "$undo"; sleep 2
t "printed undo command restores the client" cnet
cdown phone
qrun -r phone -y; t "removed again" bash -c "! grep -qF '$PPUB' $W/wg0.conf"
qrun -c phone -n wg0 -e $EP -d none -y; t "name reusable after removal" test $? -eq 0

hdr "12. interface down"
systemctl stop wg-quick@wg0
run -c dn1 -n wg0 -e $EP -d none -y >"$WORK/dn1.log" 2>&1; rc=$?
t "add while down exits 0 and says so" bash -c "[[ $rc -eq 0 ]] && grep -q 'wg0 is down' $WORK/dn1.log"
systemctl start wg-quick@wg0
t "peer loaded when wg0 starts" bash -c "wg show wg0 peers | grep -qxF \"\$(cat $W/clients/wg0/dn1.pub)\""
cup $W/clients/wg0/dn1.conf dn1; t "that client has internet" cnet; cdown dn1

hdr "13. existing interfaces: auto picks"
echo ORPHAN >$W/wg1.key; chmod 600 $W/wg1.key
ip link add dmy type dummy; ip addr add 10.8.1.1/24 dev dmy; ip link set dmy up
before=$(sha256sum $W/wg0.conf $W/wg0.key)
run -y >"$WORK/auto2.log" 2>&1; rc=$?
t "auto setup exits 0" test $rc -eq 0
t "orphan wg1.key skipped: picked wg2, orphan untouched" bash -c "test -f $W/wg2.conf && [[ \$(cat $W/wg1.key) == ORPHAN ]]"
t "next free port 51821" grep -qx 'ListenPort = 51821' $W/wg2.conf
t "subnet used by a real route skipped: 10.8.2.1/24" grep -qx 'Address = 10.8.2.1/24' $W/wg2.conf
t "wg0 files byte-identical" bash -c '[[ "$(sha256sum /etc/wireguard/wg0.conf /etc/wireguard/wg0.key)" == "$0" ]]' "$before"
ip link del dmy; rm -f $W/wg1.key

hdr "14. several interfaces"
out=$(run -c x -y 2>&1); rc=$?
t "-c -y without -n refused, says -n" bash -c "[[ $rc -ne 0 ]] && grep -q -- '-n' <<<\"\$0\"" "$out"
qrun -c twin -n wg0 -e $EP -d none -y; a=$?; qrun -c twin -n wg2 -e $EP -d none -y; b=$?
t "same client name allowed on two interfaces" test $a -eq 0 -a $b -eq 0
tn "-r -y with the name on two interfaces needs -n" run -r twin -y
qrun -r twin -n wg0 -y; t "-r -n picks the interface" bash -c "! grep -q '^# Client: twin ' $W/wg0.conf && test -e $W/clients/wg2/twin.pub"
qrun -r twin -y; t "-r without -n finds the only one left" test ! -e $W/clients/wg2/twin.pub
pty 'wg2\n\nn\n' bash "$S" -c pick -e $EP -d none >"$WORK/pick.log" 2>&1
t "interactive choice: typed name wg2 used" grep -qE 'Server interface +wg2' "$WORK/pick.log"

hdr "15. endpoint as host name / host:port"
grep -q ' vpnhost$' /etc/hosts || echo "$EP vpnhost" >>/etc/hosts
qrun -c hn -n wg2 -e vpnhost -d none -y
t "Endpoint = vpnhost:51821" grep -qx 'Endpoint = vpnhost:51821' $W/clients/wg2/hn.conf
cup $W/clients/wg2/hn.conf hn; t "host name endpoint client has internet" cnet; cdown hn
qrun -c hp -n wg2 -e vpnhost:51821 -d none -y
cup $W/clients/wg2/hp.conf hp; t "host:port endpoint client has internet" cnet; cdown hp
sed -i '/ vpnhost$/d' /etc/hosts

hdr "16. public IP lookup fails"
iptables -I OUTPUT 1 -p tcp -m multiport --dports 80,443 -j REJECT
out=$(run -c lk -n wg2 -d none -y 2>&1); rc=$?
t "-y: refuses, asks for -e, creates nothing" bash -c "[[ $rc -ne 0 ]] && grep -q -- '-e' <<<\"\$0\" && test ! -e $W/clients/wg2/lk.pub" "$out"
pty '\nn\n' bash "$S" -c lk2 -n wg2 -d none >"$WORK/lk2.log" 2>&1
t "interactive: warns the endpoint is a private address" grep -q 'private address' "$WORK/lk2.log"
iptables -D OUTPUT -p tcp -m multiport --dports 80,443 -j REJECT

hdr "17. ufw enabled after setup"
cp $W/clients/wg0/dn1.conf "$WORK/keep.src"
ufw --force enable >/dev/null
run -l >"$WORK/l1.log" 2>&1
t "-l warns: wg0 port and route rule missing" bash -c "grep -q 'does not allow UDP 51820' $WORK/l1.log && grep -q 'no route rule for wg0' $WORK/l1.log"
cup "$WORK/keep.src" keep; tn "wg0 client is dead now" cnet; cdown keep
run -c fixer -n wg0 -e $EP -d none -y >"$WORK/fix.log" 2>&1; rc=$?
t "-c warns and adds the missing rules (-y)" bash -c "[[ $rc -eq 0 ]] && grep -q \"wg0's rules are missing\" $WORK/fix.log && ufw status | grep -qE '^51820/udp +ALLOW +Anywhere' && ufw status | grep -qE 'ALLOW FWD.* on wg0'"
cup "$WORK/keep.src" keep; t "old wg0 client works again" cnet; cdown keep
t "-l no longer warns about wg0" bash -c "! bash '$S' -l 2>&1 | grep -qE 'WARNING.*(UDP 51820|rule for wg0)'"
pty '\ny\nn\nn\n' bash "$S" -c decl -n wg2 -e $EP -d none >"$WORK/decl.log" 2>&1
t "declining the offer: warned, no rule, client still added" bash -c "grep -q 'Not adding them' $WORK/decl.log && ! ufw status | grep -q 51821 && test -e $W/clients/wg2/decl.pub"

hdr "18. ufw active at setup"
ufw allow 51900/udp comment mine >/dev/null
run -n wg11 -p 51900 -y >"$WORK/wg11.log" 2>&1; t "setup exits 0" test $? -eq 0
t "existing port rule left alone, comment kept" bash -c "grep -q 'already allowed' $WORK/wg11.log && ufw status | grep '^51900/udp ' | grep -q '# mine'"
t "route rule added" bash -c "ufw status | grep -qE 'ALLOW FWD.* on wg11'"
t "no tagged FORWARD rules (ufw decides)" bash -c "[[ \$(iptables -S FORWARD | grep -c wg-server-setup-wg11) == 0 ]]"
qrun -c tab -n wg11 -e $EP -d none -y
cup $W/clients/wg11/tab.conf tab
t "client has internet with ufw" cnet
ufw route insert 1 deny in on wg11 >/dev/null
tn "ufw route deny on wg11 is honoured" cnet
ufw route delete deny in on wg11 >/dev/null
t "works again after deleting the deny" cnet
cdown tab

hdr "19. ufw edge cases"
ufw allow 51990/udp >/dev/null; v6only 51990
qrun -n wg12 -p 51990 -y
t "v6-only rule does not count: IPv4 rule added" bash -c "ufw status | grep -qE '^51990/udp +ALLOW +Anywhere'"
qrun -c v4 -n wg12 -e $EP -d none -y
cup $W/clients/wg12/v4.conf v4; t "IPv4 client handshakes and has internet" bash -c 'sleep 3; ip netns exec cli wg show v4 latest-handshakes | awk "\$2>0" | grep -q . && ip netns exec cli timeout 8 bash -c "exec 3<>/dev/tcp/1.1.1.1/443"'; cdown v4
ufw allow 51995/udp comment mine6 >/dev/null; v6only 51995
PATH="$FSC:$PATH" run -n wg13 -p 51995 -y >"$WORK/wg13.log" 2>&1
t "v6 half existed (Rule updated): warned" grep -q 'changed the comment' "$WORK/wg13.log"
t "  and the user's IPv6 rule survives the rollback" bash -c "ufw status | grep -qE '^51995/udp \(v6\) +ALLOW'"
ufw allow out 51960/udp >/dev/null
PATH="$FSC:$PATH" run -n wg14 -p 51960 -y >"$WORK/wg14.log" 2>&1
t "ALLOW OUT rule does not count (inbound rule added)" grep -q 'Rule added' "$WORK/wg14.log"
t "  rollback removed the inbound rule, kept ALLOW OUT and removed the route rule" bash -c "! ufw status | grep -qE '^51960/udp +ALLOW IN' && ufw status | grep -qE '^51960/udp +ALLOW OUT' && ! ufw status | grep -q 'on wg14'"
ufw allow from 203.0.113.5 to any port 51860 proto udp >/dev/null
PATH="$FSC:$PATH" run -n wg15 -p 51860 -y >"$WORK/wg15.log" 2>&1
t "source-limited rule does not count (general rule added)" grep -q 'Rule added' "$WORK/wg15.log"
t "  rollback kept the limited rule, removed the general one" bash -c "ufw status | grep 51860 | grep -q 203.0.113.5 && ! ufw status | grep -qE '^51860/udp +ALLOW( IN)? +Anywhere'"
PATH="$WORK/f-ufw:$PATH" run -n wg16 -p 51870 -y >"$WORK/wg16.log" 2>&1; rc=$?
t "ufw error: setup completes, warns, summary says so" bash -c "[[ $rc -eq 0 ]] && grep -q 'did not confirm' $WORK/wg16.log && grep -q 'ufw reported a problem' $WORK/wg16.log"

hdr "20. prompts with ufw"
pty 'yes\n\n' env PATH="$FSC:$PATH" bash "$S" -n wg17 -p 51890 >"$WORK/p1.log" 2>&1
t "'yes' proceeds; firewall question Enter = yes" bash -c "grep -q 'Generating key pair' $WORK/p1.log && grep -q 'Adding ufw rules' $WORK/p1.log"
pty 'Y\nn\n' bash "$S" -n wg18 -p 51880 >"$WORK/p2.log" 2>&1
t "'Y' proceeds, firewall n: completes, warns, no rule" bash -c "grep -q '^Done' $WORK/p2.log && ip link show wg18 && grep -q 'VPN will not work' $WORK/p2.log && ! ufw status | grep -q 51880"

hdr "21. SaveConfig = true (real wg-quick rewrite)"
sed -i '/^ListenPort/a SaveConfig = true' $W/wg11.conf
systemctl restart wg-quick@wg11
run -c sc1 -n wg11 -e $EP -d none -y >"$WORK/sc1.log" 2>&1
t "-c warns about SaveConfig" grep -q 'SaveConfig = true' "$WORK/sc1.log"
systemctl restart wg-quick@wg11
SC1=$(cat $W/clients/wg11/sc1.pub)
t "rewrite dropped '# Client: sc1', peer kept, hooks kept" bash -c "! grep -q '^# Client: sc1' $W/wg11.conf && grep -qF '$SC1' $W/wg11.conf && grep -q '^PostUp = .*wg-server-setup' $W/wg11.conf"
t "-l still shows sc1 by name" bash -c "bash '$S' -l | grep -qE '^ +sc1 '"
tn "-c sc1 again refused" run -c sc1 -n wg11 -e $EP -y
cup $W/clients/wg11/sc1.conf sc1; t "client works after the rewrite" cnet; cdown sc1
qrun -r sc1 -y; t "-r removes it (file and live)" bash -c "! grep -qF '$SC1' $W/wg11.conf && ! wg show wg11 peers | grep -qxF '$SC1'"
systemctl restart wg-quick@wg11
t "it does not come back after a restart" bash -c "! grep -qF '$SC1' $W/wg11.conf"

hdr "SUMMARY: $PASS passed, $FAIL failed"
for f in "${FAILED[@]}"; do echo "  failed: $f"; done
echo "Logs and client files: $WORK"
(( FAIL == 0 ))
