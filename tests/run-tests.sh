#!/usr/bin/env bash
# Test harness: runs wg-server-setup.sh against fake machines (fake ip/ss/ufw/
# systemctl/sysctl/wg). No real network, firewall or WireGuard is touched.
set -uo pipefail
SCRIPT=${1:-$(cd "$(dirname "$0")/.." && pwd)/wg-server-setup.sh}
TEST_ROOT=$(mktemp -d /tmp/wgtest.XXXXXX) || exit 1
trap 'rm -rf -- "$TEST_ROOT"' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1   [$2]"; fi; }

# ---- scenario builder -------------------------------------------------------
new_scenario() {
  T=$(mktemp -d "$TEST_ROOT/scenario.XXXXXX") || exit 1
  mkdir -p "$T/wg" "$T/sysctl.d" "$T/fake" "$T/bin" "$T/sys"
  # system tools, minus the ones that are faked or must look missing, so the
  # result does not depend on what the test machine has installed
  ln -s /usr/bin/* "$T/sys/" 2>/dev/null; ln -s /bin/* "$T/sys/" 2>/dev/null
  for x in wg wg-quick qrencode curl wget ip ss ufw systemctl sysctl iptables apt-get; do rm -f "$T/sys/$x"; done
  chmod 700 "$T/wg"
  WG_DIR=$T/wg; SYSCTL_DIR=$T/sysctl.d; FAKE=$T/fake
  # a typical server: eth0 on 192.168.1.0/24 (also the default route), loopback
  cat >"$FAKE/addr" <<'EOF'
1: lo inet 127.0.0.1/8 scope host lo
2: eth0 inet 192.168.1.10/24 brd 192.168.1.255 scope global eth0
EOF
  cat >"$FAKE/routes" <<'EOF'
default via 192.168.1.1 dev eth0 proto dhcp
192.168.1.0/24 dev eth0 proto kernel scope link src 192.168.1.10
EOF
  echo "default via 192.168.1.1 dev eth0 proto dhcp" >"$FAKE/route_default"
  printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nUNCONN 0 0 0.0.0.0:68 0.0.0.0:*\n' >"$FAKE/ss"
  echo 0 >"$FAKE/ipfwd"; : >"$FAKE/links"; : >"$FAKE/log"
  echo "Status: inactive" >"$FAKE/ufw_status"
  : >"$T/in"

  cat >"$T/bin/ip" <<'EOF'
#!/bin/bash
F=${FAKE:?}
case "$*" in
  "-4 -o addr show") cat "$F/addr" ;;
  "-4 route show default") cat "$F/route_default" ;;
  "-4 route show") cat "$F/routes" ;;
  "link show "*) grep -qx "${3}" "$F/links" ;;
  "link delete "*) echo "ip link delete $3" >>"$F/log"; grep -vx "$3" "$F/links" >"$F/links.n"; mv "$F/links.n" "$F/links" ;;
  *) echo "fake ip: unhandled: $*" >&2; exit 1 ;;
esac
EOF
  cat >"$T/bin/ss" <<'EOF'
#!/bin/bash
cat "${FAKE:?}/ss"
EOF
  cat >"$T/bin/ufw" <<'EOF'
#!/bin/bash
F=${FAKE:?}
if [[ $1 == status ]]; then
  touch "$F/ufw-probed"
  if [[ -n ${FAKE_UFW_GERMAN:-} && ${LC_ALL:-} != C ]]; then sed 's/^Status: active/Status: aktiv/; s/ALLOW/ERLAUBEN/' "$F/ufw_status"; else cat "$F/ufw_status"; fi
  exit 0
fi
echo "ufw $*" >>"$F/log"; echo "LC_ALL=${LC_ALL:-}" >>"$F/ufw_env"
if [[ -n ${FAKE_UFW_ERROR:-} ]]; then echo "ERROR: problem running ufw-init"; exit 1
elif [[ -n ${FAKE_UFW_MIXED:-} && "$*" == *"$FAKE_UFW_MIXED"* ]]; then printf 'Skipping adding existing rule\nRule added (v6)\n'
elif [[ -n ${FAKE_UFW_V6UPD:-} && "$*" == *"$FAKE_UFW_V6UPD"* ]]; then printf 'Rule added\nRule updated (v6)\n'
elif [[ -n ${FAKE_UFW_EXISTING:-} && "$*" == *"$FAKE_UFW_EXISTING"* ]]; then echo "Skipping adding existing rule"; else echo "Rule added"; fi
EOF
  cat >"$T/bin/systemctl" <<'EOF'
#!/bin/bash
F=${FAKE:?}
case "$1" in
  is-active) [[ -n ${FAKE_FIREWALLD:-} ]]; exit $? ;;
  enable) echo "systemctl $*" >>"$F/log"; [[ -z ${FAKE_SYSTEMCTL_FAIL:-} ]] && { echo "${3#wg-quick@}" >>"$F/links"; exit 0; }; exit 1 ;;
  disable) echo "systemctl $*" >>"$F/log"; exit 0 ;;
esac
EOF
  cat >"$T/bin/sysctl" <<'EOF'
#!/bin/bash
F=${FAKE:?}
case "$*" in
  "-n net.ipv4.ip_forward") cat "$F/ipfwd" ;;
  "-q -w net.ipv4.ip_forward=1") echo 1 >"$F/ipfwd"; echo "sysctl set ip_forward" >>"$F/log" ;;
  "-q -w net.ipv4.ip_forward=0") echo 0 >"$F/ipfwd"; echo "sysctl restore ip_forward=0" >>"$F/log" ;;
  *) echo "fake sysctl: unhandled: $*" >&2; exit 1 ;;
esac
EOF
  cat >"$T/bin/wg" <<'EOF'
#!/bin/bash
F=${FAKE:?}
case "$1" in
  genkey|genpsk) head -c32 /dev/urandom | base64 ;;
  pubkey) read -r k; h=$(printf '%s' "$k" | sha256sum | cut -c1-64); printf "$(sed 's/../\\x&/g' <<<"$h")" | base64 ;;
  show)
    if [[ $2 == interfaces ]]; then cat "$F/links"
    elif [[ $2 == all && $3 == peers ]]; then awk '{print $1 "\t" $2}' "$F/peers"
    elif [[ $3 == allowed-ips ]]; then awk -v i="$2" '$1 == i {print $2 "\t" $3}' "$F/peers"
    elif [[ $3 == peers ]]; then awk -v i="$2" '$1 == i {print $2}' "$F/peers"
    elif [[ $3 == latest-handshakes ]]; then awk -v i="$2" '$1 == i {print $2 "\t" (i == "wg0" ? "'"$(date +%s)"'" : 0)}' "$F/peers"
    fi ;;
  set)
    echo "wg $*" >>"$F/log"
    if [[ " $* " == *" remove "* ]]; then [[ -n ${FAKE_WG_REMOVE_FAIL:-} ]] && exit 1
      [[ -n ${FAKE_WG_REMOVE_KILL:-} ]] && { kill -TERM $PPID; sleep 2; exit 1; }; awk -v k="$4" '$2 != k' "$F/peers" >"$F/peers.n"; mv "$F/peers.n" "$F/peers"; exit 0; fi
    [[ -n ${FAKE_WG_SET_FAIL:-} ]] && { echo "fake wg set failure" >&2; exit 1; }
    psk=""; ips=""; a=("$@")
    for ((j=0; j<${#a[@]}; j++)); do
      [[ ${a[j]} == preshared-key ]] && psk=$(cat "${a[j+1]}")
      [[ ${a[j]} == allowed-ips ]] && ips=${a[j+1]}
    done
    printf '%s %s %s %s\n' "$2" "$4" "$ips" "$psk" >>"$F/peers" ;;
esac
EOF
  cat >"$T/bin/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >>"${FAKE:?}/log"
[[ -s $FAKE/public_ip ]] && { cat "$FAKE/public_ip"; exit 0; }
exit 6
EOF
  cat >"$T/bin/qrencode" <<'EOF'
#!/bin/bash
cat >/dev/null; echo "FAKE-QR-CODE"
EOF
  echo 203.0.113.7 >"$FAKE/public_ip"; : >"$FAKE/peers"
  cat >"$T/bin/iptables" <<'EOF'
#!/bin/bash
[[ "$*" == "-S FORWARD" && -n ${FAKE_FWD_DROP:-} ]] && echo "-P FORWARD DROP"
exit 0
EOF
  cat >"$T/bin/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >>"${FAKE:?}/log"
EOF
  chmod +x "$T"/bin/*
}

# existing_wg NAME ADDR PORT : an already-configured, running interface
existing_wg() {
  printf '[Interface]\nAddress = %s\nListenPort = %s\nPrivateKey = EXISTINGSECRET%s\n\n[Peer]\nPublicKey = abc\nAllowedIPs = %s/32\n' \
    "$2" "$3" "$1" "${2%.*}.2" >"$WG_DIR/$1.conf"
  echo "OLDKEY$1" >"$WG_DIR/$1.key"; echo "OLDPUB$1" >"$WG_DIR/$1.pub"
  chmod 600 "$WG_DIR"/"$1".*
  echo "$1" >>"$FAKE/links"
  echo "9: $1 inet $2 scope global $1" >>"$FAKE/addr"
  echo "${2%.*}.0/${2#*/} dev $1 proto kernel scope link src ${2%/*}" >>"$FAKE/routes"
  echo "UNCONN 0 0 0.0.0.0:$3 0.0.0.0:*" >>"$FAKE/ss"
}

snapshot() { (cd "$WG_DIR" && find . -type f ! -name '.wgsetup.*' | sort | xargs -r sha256sum); }

# run ARGS... : answers come from $T/in
run() {
  PATH="$T/bin:$T/sys" FAKE="$FAKE" WG_SETUP_TEST=1 WG_DIR="$WG_DIR" \
    SYSCTL_DIR="$SYSCTL_DIR" SYSCTL_SCAN="$SYSCTL_DIR $T/sysctl.conf" WG_SETUP_INPUT="$T/in" \
    bash "$SCRIPT" "$@" >"$T/out" 2>&1 </dev/null
  RC=$?
}
cfg() { grep -E "^$2 *=" "$WG_DIR/$1.conf" | head -1 | sed 's/^[^=]*= *//'; }

# ---- unit tests: overlap math ----------------------------------------------
echo "== overlap math"
WG_SETUP_SOURCE_ONLY=1 WG_SETUP_TEST=1 WG_DIR=/x SYSCTL_DIR=/x SYSCTL_SCAN=/x source "$SCRIPT"
set +e
t() { if overlaps "$1" "$2"; then r=yes; else r=no; fi; check "overlaps $1 vs $2 = $3" "[[ $r == $3 ]]"; }
t 10.8.0.1/24 10.8.0.0/24 yes
t 10.8.0.1/24 10.8.1.0/24 no
t 10.8.0.1/24 10.8.0.77/32 yes
t 10.8.0.1/24 10.0.0.0/8 yes
t 192.168.1.10/24 192.168.2.10/24 no
t 192.168.1.0/25 192.168.1.200/25 no
t 192.168.1.0/24 192.168.1.200/25 yes
t 172.16.0.0/12 172.31.255.255/32 yes
t 172.16.0.0/12 172.32.0.1/32 no
t 010.8.0.1/24 10.8.0.5/32 yes
check "valid_ip rejects 256" "! valid_ip 10.8.0.256"
check "valid_ip rejects junk" "! valid_ip 10.8.0"
check "valid_ip accepts normal" "valid_ip 10.8.0.1"
check "int2ip(ip2int x) round trip" "[[ \$(int2ip \$(ip2int 10.9.8.7)) == 10.9.8.7 ]]"

# ---- 1 fresh machine, no arguments -----------------------------------------
echo "== 1 fresh server, no arguments, -y"
new_scenario; run -y
check "exit 0" "[[ $RC -eq 0 ]]"
check "picked wg0" "[[ -f $WG_DIR/wg0.conf ]]"
check "default port 51820" "[[ \$(cfg wg0 ListenPort) == 51820 ]]"
check "default subnet 10.8.0.1/24" "[[ \$(cfg wg0 Address) == 10.8.0.1/24 ]]"
check "key/pub/conf all mode 600" "[[ \$(stat -c %a $WG_DIR/wg0.conf $WG_DIR/wg0.key $WG_DIR/wg0.pub | sort -u) == 600 ]]"
check "NAT rule scoped to the subnet, tagged, not tied to eth0" "grep -q '^PostUp = iptables -t nat -C POSTROUTING -s 10.8.0.0/24 ! -d 10.8.0.0/24 -m comment --comment wg-server-setup-%i -j MASQUERADE' $WG_DIR/wg0.conf && ! grep -q eth0 $WG_DIR/wg0.conf"
check "no '#' in hooks (wg-quick would cut the line)" "! grep -q '^Post.*#' $WG_DIR/wg0.conf"
check "ip forwarding file created (644)" "[[ \$(stat -c %a $SYSCTL_DIR/99-wireguard-wg0.conf) == 644 ]]"
check "service enabled" "grep -q 'systemctl enable --now wg-quick@wg0' $FAKE/log"
check "no ufw commands (ufw inactive)" "! grep -q '^ufw ' $FAKE/log"
check "installed wireguard? (fake wg present, so no)" "! grep -q 'install' $FAKE/log"
check "no leftover temp files" "[[ -z \$(find $WG_DIR $SYSCTL_DIR -name '.wgsetup.*') ]]"
check "output says no firewall rules added" "grep -q 'no active ufw' $T/out"

# ---- 2 existing wg0: auto picks wg1, nothing of wg0 changes -----------------
echo "== 2 existing wg0 on 51820 / 10.8.0.1/24"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; echo 1 >"$FAKE/ipfwd"
echo "net.ipv4.ip_forward=1" >"$SYSCTL_DIR/99-wireguard-wg0.conf"
before=$(snapshot); run -y
check "exit 0" "[[ $RC -eq 0 ]]"
check "new interface is wg1" "[[ -f $WG_DIR/wg1.conf ]]"
check "port 51821" "[[ \$(cfg wg1 ListenPort) == 51821 ]]"
check "subnet 10.8.1.1/24" "[[ \$(cfg wg1 Address) == 10.8.1.1/24 ]]"
check "wg0 files byte-identical" "[[ \"\$(snapshot | grep wg0)\" == \"\$(echo \"$before\" | grep wg0)\" ]]"
check "wg1 got its own key (not wg0's)" "[[ \$(cat $WG_DIR/wg1.key) != OLDKEYwg0 ]]"
check "forwarding already persistent: no sysctl file" "[[ ! -e $SYSCTL_DIR/99-wireguard-wg1.conf ]]"
check "plan lists existing wg0" "grep -q 'wg0 .*10.8.0.1/24.*51820.*up' $T/out"

# ---- 3 explicit values that conflict -> stop, nothing changed ----------------
echo "== 3 explicit conflicting values stop the script"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; before=$(snapshot)
run -y -i 10.8.0.50/24
check "overlapping -i refused" "[[ $RC -ne 0 ]] && grep -q 'overlaps' $T/out"
check "nothing changed (overlap)" "[[ \"\$(snapshot)\" == \"$before\" ]] && [[ ! -s $FAKE/log ]]"
run -y -p 51820
check "used -p refused" "[[ $RC -ne 0 ]] && grep -q 'already in use' $T/out"
check "nothing changed (port)" "[[ \"\$(snapshot)\" == \"$before\" ]] && [[ ! -s $FAKE/log ]]"
run -y -n wg0
check "existing -n refused" "[[ $RC -ne 0 ]] && grep -q 'already in use' $T/out"
run -y -i 192.168.1.77/24
check "-i overlapping the server's own LAN refused" "[[ $RC -ne 0 ]] && grep -q 'eth0' $T/out"
run -y -i 10.8.5.0/24
check "-i network address refused" "[[ $RC -ne 0 ]] && grep -q 'network or broadcast' $T/out"
run -y -p 99999
check "bad port refused" "[[ $RC -ne 0 ]]"
run -y -n 'bad name!'
check "bad name refused" "[[ $RC -ne 0 ]]"
run -f
check "removed -f explained" "[[ $RC -ne 0 ]] && grep -q 'removed' $T/out"

# ---- 4 auto-pick avoids the server's real networks ---------------------------
echo "== 4 auto subnet avoids host networks"
new_scenario
echo "3: docker0 inet 10.8.0.1/16 scope global docker0" >>"$FAKE/addr"
echo "10.8.0.0/16 dev docker0 proto kernel scope link src 10.8.0.1" >>"$FAKE/routes"
run -y
check "skipped 10.8.x entirely, picked 10.9.0.1/24" "[[ \$(cfg wg0 Address) == 10.9.0.1/24 ]]"
new_scenario
echo "0.0.0.0/1 dev tun9" >>"$FAKE/routes"; echo "128.0.0.0/1 dev tun9" >>"$FAKE/routes"
run -y
check "full-tunnel style /1 routes do not block auto-pick" "[[ \$(cfg wg0 Address) == 10.8.0.1/24 ]]"
new_scenario; echo "UNCONN 0 0 0.0.0.0:51820 0.0.0.0:*" >>"$FAKE/ss"; echo "UNCONN 0 0 [::]:51821 [::]:*" >>"$FAKE/ss"
run -y
check "busy UDP ports (v4 and v6 listeners) skipped: 51822" "[[ \$(cfg wg0 ListenPort) == 51822 ]]"

# ---- 5 stray key files: never reused, never overwritten ----------------------
echo "== 5 orphan key file named wg0.key"
new_scenario; echo "ORPHAN" >"$WG_DIR/wg0.key"; chmod 600 "$WG_DIR/wg0.key"; before=$(snapshot)
run -y
check "skips wg0, uses wg1" "[[ -f $WG_DIR/wg1.conf ]] && [[ ! -e $WG_DIR/wg0.conf ]]"
check "orphan untouched" "[[ \$(cat $WG_DIR/wg0.key) == ORPHAN ]]"

# ---- 6 confirmation behaviour ------------------------------------------------
echo "== 6 confirmation"
new_scenario; printf 'n\n' >"$T/in"; before=$(snapshot); run
check "answering n changes nothing" "[[ $RC -eq 0 ]] && [[ \"\$(snapshot)\" == \"$before\" ]] && [[ ! -s $FAKE/log ]] && grep -q Cancelled $T/out"
new_scenario; printf '\n' >"$T/in"; run
check "Enter alone = no (explicit yes required)" "[[ ! -e $WG_DIR/wg0.conf ]]"
new_scenario; printf 'yes\n' >"$T/in"; run
check "'yes' proceeds" "[[ -f $WG_DIR/wg0.conf ]]"
new_scenario; printf 'Y\n' >"$T/in"; run
check "'Y' proceeds" "[[ -f $WG_DIR/wg0.conf ]]"
new_scenario; : >"$T/in"; run
check "EOF on input = no" "[[ ! -e $WG_DIR/wg0.conf ]]"
PATH="$T/bin:$T/sys" FAKE="$FAKE" WG_SETUP_TEST=1 WG_DIR="$WG_DIR" SYSCTL_DIR="$SYSCTL_DIR" SYSCTL_SCAN="$SYSCTL_DIR" WG_SETUP_INPUT=/nonexistent/tty bash "$SCRIPT" >"$T/out" 2>&1 </dev/null; RC=$?
check "no terminal and no -y: aborts, says so, changes nothing" "[[ $RC -ne 0 ]] && grep -q 'no terminal' $T/out && [[ -z \$(ls $WG_DIR) ]]"

# ---- 7 ufw behaviour ---------------------------------------------------------
echo "== 7 ufw"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; printf 'y\ny\n' >"$T/in"; run
check "plan answer y + firewall y: rules added" "grep -q '^ufw allow 51820/udp' $FAKE/log && grep -q '^ufw route allow in on wg0 out on eth0 from 10.8.0.0/24' $FAKE/log"
check "no SSH rule touched" "! grep -qi 'ssh\|22' $FAKE/log"
check "never enabled or reset ufw" "! grep -Eq '^ufw (enable|--force|reset|default)' $FAKE/log"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; printf 'y\n\n' >"$T/in"; run
check "firewall question: Enter = yes (default)" "grep -q '^ufw allow 51820/udp' $FAKE/log"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; printf 'y\nn\n' >"$T/in"; run
check "firewall n: install still completes" "[[ $RC -eq 0 ]] && [[ -f $WG_DIR/wg0.conf ]] && grep -q 'systemctl enable' $FAKE/log"
check "firewall n: no ufw rules added" "! grep -q '^ufw ' $FAKE/log"
check "firewall n: warns the VPN will not work" "grep -q 'VPN will not work' $T/out"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; run -y
check "-y accepts the firewall rules too" "grep -q '^ufw allow 51820/udp' $FAKE/log"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; printf 'n\n' >"$T/in"; run
check "ufw active but plan declined: no rules, no files" "[[ ! -s $FAKE/log ]]"
new_scenario; run -y
check "ufw inactive: never asked about rules" "! grep -q 'Add these ufw rules' $T/out"
new_scenario; FAKE_FIREWALLD=1 run -y
check "firewalld active: told to manage it themselves" "grep -q 'firewalld is active' $T/out"

# ---- 8 argument order --------------------------------------------------------
echo "== 8 argument order does not matter"
new_scenario; run -y -p 12345 -i 10.9.0.1 -n vpnA; a1=$(cat "$WG_DIR/vpnA.conf" | grep -v PrivateKey)
new_scenario; run -n vpnA -i 10.9.0.1 -y -p 12345; a2=$(cat "$WG_DIR/vpnA.conf" | grep -v PrivateKey)
check "same result either order" '[[ "$a1" == "$a2" && -n "$a1" ]]'
check "explicit values honoured" "[[ \$(cfg vpnA ListenPort) == 12345 && \$(cfg vpnA Address) == 10.9.0.1/24 ]]"

# ---- 9 rollback on failure ---------------------------------------------------
echo "== 9 failure rolls back only this run's work"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; echo "Status: active" >"$FAKE/ufw_status"; before=$(snapshot)
FAKE_SYSTEMCTL_FAIL=1 run -y
check "script failed" "[[ $RC -ne 0 ]]"
check "new wg1 files removed" "[[ ! -e $WG_DIR/wg1.conf && ! -e $WG_DIR/wg1.key && ! -e $WG_DIR/wg1.pub ]]"
check "new sysctl file removed" "[[ ! -e $SYSCTL_DIR/99-wireguard-wg1.conf ]]"
check "ufw rules it added were deleted" "grep -q '^ufw delete allow 51821/udp' $FAKE/log && grep -q '^ufw route delete allow in on wg1 out on eth0 from 10.8.1.0/24' $FAKE/log"
check "existing wg0 untouched" "[[ \"\$(snapshot)\" == \"$before\" ]]"
check "no ufw delete of anything else" "! grep -q 'delete allow 51820' $FAKE/log"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; FAKE_UFW_EXISTING="51820/udp" FAKE_SYSTEMCTL_FAIL=1 run -y
check "pre-existing identical ufw rule is NOT deleted on rollback" "! grep -q '^ufw delete allow 51820/udp' $FAKE/log"

# ---- 10 missing tools ---------------------------------------------------------
echo "== 10 missing packages"
new_scenario; rm "$T/bin/wg"
PATH="$T/bin:$T/sys" FAKE="$FAKE" WG_SETUP_TEST=1 WG_DIR="$WG_DIR" SYSCTL_DIR="$SYSCTL_DIR" SYSCTL_SCAN="$SYSCTL_DIR" WG_SETUP_INPUT="$T/in" bash "$SCRIPT" -y >"$T/out" 2>&1 </dev/null; RC=$?
check "wg missing: plan lists package install, apt-get called, then fails safely at keygen (no fake wg)" "grep -q 'install wireguard' $T/out && grep -q 'apt-get install' $FAKE/log && [[ -z \$(ls $WG_DIR) ]]"

# ============================================================ clients (-c)
# a valid-looking client public key that is not on the server
KEYA=$(head -c32 /dev/urandom | base64)
peerline() { grep -A4 "^# Client: $1 " "$WG_DIR/$2.conf"; }

echo "== 11 -c with no server set up"
new_scenario; run -c laptop -y
check "refused, tells to set up a server first" "[[ $RC -ne 0 ]] && grep -q 'Set one up first' $T/out"
check "nothing created" "[[ -z \$(ls -A $WG_DIR) ]] && [[ ! -s $FAKE/log ]]"

echo "== 12 -c on one server, generated keys, -y"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; orig=$(cat "$WG_DIR/wg0.conf"); osize=$(stat -c %s "$WG_DIR/wg0.conf")
run -c laptop -y
CF=$WG_DIR/clients/wg0/laptop.conf
check "exit 0" "[[ $RC -eq 0 ]]"
check "client file created, mode 600" "[[ \$(stat -c %a $CF) == 600 ]]"
check "clients dirs are mode 700" "[[ \$(stat -c %a $WG_DIR/clients $WG_DIR/clients/wg0 | sort -u) == 700 ]]"
check "next free IP is .3 (.1 server, .2 existing peer)" "grep -qx 'Address = 10.8.0.3/32' $CF"
check "client has a real private key" "grep -Eq '^PrivateKey = [A-Za-z0-9+/]{43}=$' $CF"
check "client endpoint = detected public IP + wg0 port" "grep -qx 'Endpoint = 203.0.113.7:51820' $CF"
check "client server-key = wg0's public key" "[[ \$(grep '^PublicKey' $CF | sed 's/.*= //') == \$(printf EXISTINGSECRETwg0 | FAKE=$FAKE $T/bin/wg pubkey) ]]"
check "client full tunnel incl. IPv6 (no leak), keepalive, DNS" "grep -qx 'AllowedIPs = 0.0.0.0/0, ::/0' $CF && grep -qx 'PersistentKeepalive = 25' $CF && grep -qx 'DNS = 1.1.1.1, 1.0.0.1' $CF"
check "server conf: original content untouched (only appended)" "[[ \"\$(head -c $osize $WG_DIR/wg0.conf)\" == \"$orig\" ]]"
cpub=$(printf '%s\n' "$(grep '^PrivateKey' "$CF" | sed 's/.*= //')" | FAKE="$FAKE" "$T/bin/wg" pubkey)
check "server peer block has the client's public key and /32" "peerline laptop wg0 | grep -qx 'PublicKey = $cpub' && peerline laptop wg0 | grep -qx 'AllowedIPs = 10.8.0.3/32'"
check "default: no preshared key on either side" "! grep -qi presharedkey $CF && ! peerline laptop wg0 | grep -qi presharedkey"
check "added live with wg set, no preshared-key (no restart)" "grep -q '^wg set wg0 peer $cpub allowed-ips 10.8.0.3/32' $FAKE/log && ! grep -q 'preshared-key' $FAKE/log && ! grep -q 'systemctl' $FAKE/log"
check "QR code shown" "grep -q FAKE-QR-CODE $T/out"
check "hint to delete the file" "grep -q 'sudo rm $CF' $T/out"
check "wg0 key files untouched" "[[ \$(cat $WG_DIR/wg0.key) == OLDKEYwg0 ]]"
check "no leftover temp files" "[[ -z \$(find $WG_DIR -name '.wgsetup.*') ]]"

echo "== 13 duplicate name, next client"
before=$(snapshot); : >"$FAKE/log"; run -c laptop -y
check "same name refused" "[[ $RC -ne 0 ]] && grep -q 'already exists' $T/out"
check "nothing changed" "[[ \"\$(snapshot)\" == \"$before\" ]] && [[ ! -s $FAKE/log ]]"
rm "$CF"; run -c laptop -y
check "name still refused after the client .conf was deleted (.pub kept)" "[[ $RC -ne 0 ]] && grep -q 'already exists' $T/out"
rm "${CF%.conf}.pub"; run -c laptop -y
check "name still refused with both files gone (found in wg0.conf)" "[[ $RC -ne 0 ]] && grep -q 'already in' $T/out"
run -c phone -y
check "second client gets .4" "grep -qx 'Address = 10.8.0.4/32' $WG_DIR/clients/wg0/phone.conf"
: >"$FAKE/peers"; run -c tablet -y
check "third client gets .5 even with the live table empty (reads wg0.conf)" "grep -qx 'Address = 10.8.0.5/32' $WG_DIR/clients/wg0/tablet.conf"
echo "wg0 LIVEONLYKEY 10.8.0.6/32 x" >>"$FAKE/peers"; run -c tv -y
check "skips an address used only in the live interface (.6), takes .7" "grep -qx 'Address = 10.8.0.7/32' $WG_DIR/clients/wg0/tv.conf"

echo "== 14 -k: client's own public key"
new_scenario; existing_wg wg0 10.8.0.1/24 51820
run -c laptop -k "$KEYA" -y
CF=$WG_DIR/clients/wg0/laptop.conf
check "exit 0" "[[ $RC -eq 0 ]]"
check "placeholder instead of a private key" "grep -qx \"PrivateKey = <paste the client's private key here>\" $CF"
check "server peer uses the given key" "peerline laptop wg0 | grep -qxF 'PublicKey = $KEYA'"
check "no QR code, no delete hint" "! grep -q FAKE-QR-CODE $T/out && ! grep -q 'sudo rm' $T/out"
before=$(snapshot)
run -c other -k "$KEYA" -y
check "key already used by a peer refused" "[[ $RC -ne 0 ]] && grep -q 'already used' $T/out && [[ \"\$(snapshot)\" == \"$before\" ]]"
run -c other -k "not-a-key" -y
check "malformed key refused" "[[ $RC -ne 0 ]] && grep -q 'not a WireGuard public key' $T/out"
run -c other -k "${KEYA%?}" -y
check "43-character key refused" "[[ $RC -ne 0 ]]"
run -c other -k "$(printf EXISTINGSECRETwg0 | FAKE="$FAKE" "$T/bin/wg" pubkey)" -y
check "server's own key refused" "[[ $RC -ne 0 ]] && grep -q 'already used' $T/out"
check "nothing changed by refused keys" "[[ \"\$(snapshot)\" == \"$before\" ]]"

echo "== 15 interactive key question"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; KEYB=$(head -c32 /dev/urandom | base64)
printf 'garbage\n%s\ny\n' "$KEYB" >"$T/in"; run -c laptop
check "bad paste re-asked, then the good key used" "[[ $RC -eq 0 ]] && grep -q 'Try again' $T/out && peerline laptop wg0 | grep -qxF 'PublicKey = $KEYB'"
printf '\ny\n' >"$T/in"; run -c phone
check "Enter generates a key pair" "[[ $RC -eq 0 ]] && grep -Eq '^PrivateKey = [A-Za-z0-9+/]{43}=$' $WG_DIR/clients/wg0/phone.conf"
printf 'x\nx\nx\n' >"$T/in"; before=$(snapshot); run -c tablet
check "3 bad pastes: stops, nothing changed" "[[ $RC -ne 0 ]] && [[ \"\$(snapshot)\" == \"$before\" ]]"
printf '\nn\n' >"$T/in"; run -c tablet
check "answering n at the plan changes nothing" "[[ $RC -eq 0 ]] && grep -q Cancelled $T/out && [[ \"\$(snapshot)\" == \"$before\" ]]"
printf '\n\n' >"$T/in"; run -c tablet
check "Enter at the plan = no" "[[ \"\$(snapshot)\" == \"$before\" ]]"
PATH="$T/bin:$T/sys" FAKE="$FAKE" WG_SETUP_TEST=1 WG_DIR="$WG_DIR" SYSCTL_DIR="$SYSCTL_DIR" SYSCTL_SCAN="$SYSCTL_DIR" WG_SETUP_INPUT=/nonexistent/tty bash "$SCRIPT" -c tablet >"$T/out" 2>&1 </dev/null; RC=$?
check "no terminal and no -y: aborts, changes nothing" "[[ $RC -ne 0 ]] && grep -q 'no terminal' $T/out && [[ \"\$(snapshot)\" == \"$before\" ]]"

echo "== 16 several interfaces"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; existing_wg wg1 10.8.1.1/24 51821; before=$(snapshot)
run -c laptop -y
check "-y without -n refused, says to use -n" "[[ $RC -ne 0 ]] && grep -q -- '-n' $T/out && [[ \"\$(snapshot)\" == \"$before\" ]]"
check "lists the interfaces" "grep -q 'wg0 .*10.8.0.1/24' $T/out && grep -q 'wg1 .*10.8.1.1/24' $T/out"
run -c laptop -n wg1 -y
CF=$WG_DIR/clients/wg1/laptop.conf
check "-n wg1: address from wg1's subnet" "grep -qx 'Address = 10.8.1.3/32' $CF"
check "-n wg1: endpoint uses wg1's port" "grep -qx 'Endpoint = 203.0.113.7:51821' $CF"
check "-n wg1: server key is wg1's" "[[ \$(grep '^PublicKey' $CF | sed 's/.*= //') == \$(printf EXISTINGSECRETwg1 | FAKE=$FAKE $T/bin/wg pubkey) ]]"
check "-n wg1: wg0.conf untouched" "[[ \"\$(snapshot | grep 'wg0.conf')\" == \"\$(echo \"$before\" | grep 'wg0.conf')\" ]]"
printf '2\n\ny\n' >"$T/in"; run -c phone
check "interactive choice 2 -> wg1" "[[ -f $WG_DIR/clients/wg1/phone.conf ]]"
printf '7\nwg0\n\ny\n' >"$T/in"; run -c tablet
check "invalid choice re-asked, name accepted" "grep -q 'Not one of' $T/out && [[ -f $WG_DIR/clients/wg0/tablet.conf ]]"
run -c laptop -n wg5 -y
check "unknown -n refused and lists choices" "[[ $RC -ne 0 ]] && grep -q 'is not one of these' $T/out && grep -q 'wg1 .*10.8.1.1' $T/out"
check "same client name is allowed on another interface" "run -c laptop -n wg0 -y; [[ \$RC -eq 0 && -f $WG_DIR/clients/wg0/laptop.conf ]]"

echo "== 17 -i client address"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; before=$(snapshot)
run -c a -i 10.8.0.2 -y;   check "taken by a peer refused" "[[ $RC -ne 0 ]] && grep -q 'already used' $T/out"
run -c a -i 10.8.0.1 -y;   check "server address refused" "[[ $RC -ne 0 ]] && grep -q 'already used' $T/out"
run -c a -i 10.8.0.0 -y;   check "network address refused" "[[ $RC -ne 0 ]] && grep -q 'not a usable' $T/out"
run -c a -i 10.8.0.255 -y; check "broadcast refused" "[[ $RC -ne 0 ]]"
run -c a -i 10.9.0.5 -y;   check "outside the subnet refused" "[[ $RC -ne 0 ]] && grep -q 'not a usable' $T/out"
run -c a -i 10.8.0.300 -y; check "junk refused" "[[ $RC -ne 0 ]]"
check "nothing changed by refused -i" "[[ \"\$(snapshot)\" == \"$before\" ]]"
run -c a -i 10.8.0.50/32 -y; check "free -i used (with /32)" "grep -qx 'Address = 10.8.0.50/32' $WG_DIR/clients/wg0/a.conf"

echo "== 18 endpoint"
new_scenario; existing_wg wg0 10.8.0.1/24 51820
run -c a -e vpn.example.com -y; check "-e host keeps the port" "grep -qx 'Endpoint = vpn.example.com:51820' $WG_DIR/clients/wg0/a.conf"
check "-e: no IP lookup made" "! grep -q '^curl' $FAKE/log"
run -c b -e 198.51.100.4:443 -y; check "-e host:port" "grep -qx 'Endpoint = 198.51.100.4:443' $WG_DIR/clients/wg0/b.conf"
run -c c -e 'bad host!' -y; check "bad -e refused" "[[ $RC -ne 0 ]]"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; sed -i 's/192.168.1.10/198.51.100.20/' "$FAKE/addr"
run -c a -y; check "public IP on the default interface used directly, no lookup" "grep -qx 'Endpoint = 198.51.100.20:51820' $WG_DIR/clients/wg0/a.conf && ! grep -q '^curl' $FAKE/log"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; : >"$FAKE/public_ip"
run -c a -y; check "lookup fails under -y: refuses, asks for -e, nothing changed" "[[ $RC -ne 0 ]] && grep -q 'give the endpoint with -e' $T/out && [[ ! -e $WG_DIR/clients/wg0/a.conf ]]"
printf '\ny\n' >"$T/in"; run -c a
check "lookup fails interactively: local IP shown with a warning" "[[ $RC -eq 0 ]] && grep -qx 'Endpoint = 192.168.1.10:51820' $WG_DIR/clients/wg0/a.conf && grep -q 'private address' $T/out"

echo "== 19 failure undoes the client"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; before=$(snapshot)
FAKE_WG_SET_FAIL=1 run -c laptop -y
check "script failed" "[[ $RC -ne 0 ]]"
check "wg0.conf byte-identical again, client file removed" "[[ \"\$(snapshot)\" == \"$before\" ]]"
check "live peer removed" "grep -q '^wg set wg0 peer .* remove' $FAKE/log && [[ ! -s $FAKE/peers ]]"

echo "== 20 interface down, odd config, qrencode missing, -d"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; : >"$FAKE/links"
run -c laptop -y
check "down: peer persisted, no wg set, tells how to start" "[[ $RC -eq 0 ]] && peerline laptop wg0 | grep -q AllowedIPs && ! grep -q '^wg set' $FAKE/log && grep -q 'systemctl start wg-quick@wg0' $T/out"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; printf 'AllowedIPs = 10.8.0.9/32' >>"$WG_DIR/wg0.conf"
run -c laptop -y
check "config without final newline: new block starts on its own line" "grep -qx 'AllowedIPs = 10.8.0.9/32' $WG_DIR/wg0.conf && grep -q '^# Client: laptop' $WG_DIR/wg0.conf"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; rm "$T/bin/qrencode"
run -c laptop -y
check "qrencode missing: apt-get installs it, client still added" "[[ $RC -eq 0 ]] && grep -q 'apt-get install -y -qq qrencode' $FAKE/log"
run -c phone -d 9.9.9.9,149.112.112.112 -y
check "-d sets client DNS" "grep -qx 'DNS = 9.9.9.9, 149.112.112.112' $WG_DIR/clients/wg0/phone.conf"

echo "== 21 option checks"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; before=$(snapshot)
run -k "$KEYA" -y;         check "-k without -c refused" "[[ $RC -ne 0 ]] && grep -q 'only used with -c' $T/out"
run -e 1.2.3.4 -y;         check "-e without -c refused" "[[ $RC -ne 0 ]]"
run -c a -p 51820 -y;      check "-p with -c refused" "[[ $RC -ne 0 ]] && grep -q 'server setup' $T/out"
run -c 'bad name' -y;      check "bad client name refused" "[[ $RC -ne 0 ]] && grep -q 'invalid client name' $T/out"
run -c '../x' -y;          check "path-like client name refused" "[[ $RC -ne 0 ]]"
check "nothing changed by refused options" "[[ \"\$(snapshot)\" == \"$before\" ]]"
new_scenario; run -y
check "server setup now points to -c for clients" "grep -q -- '-c CLIENT_NAME -n wg0' $T/out"

# ============================================================ review fixes
echo "== 22 ufw: language-proof, partly existing rules are never rolled back"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; run -y
check "ufw runs with LC_ALL=C" "grep -qx 'LC_ALL=C' $FAKE/ufw_env && ! grep -qvx 'LC_ALL=C' $FAKE/ufw_env"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; FAKE_UFW_MIXED="51820/udp" FAKE_SYSTEMCTL_FAIL=1 run -y
check "v4 existed, v6 added: warned, and not deleted on rollback" "grep -q 'already existed' $T/out && ! grep -q '^ufw delete allow 51820/udp' $FAKE/log"
check "the fully new route rule is still rolled back" "grep -q '^ufw route delete allow in on wg0' $FAKE/log"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; FAKE_UFW_V6UPD="51820/udp" FAKE_SYSTEMCTL_FAIL=1 run -y
check "v6 existed with another comment (Rule updated): warned, and not deleted on rollback" "grep -q 'already existed' $T/out && grep -q 'changed the comment' $T/out && ! grep -q '^ufw delete allow 51820/udp' $FAKE/log"

new_scenario; printf 'Status: active\n\nTo  Action  From\n51820/udp                  ALLOW       Anywhere\n51820/udp (v6)             ALLOW       Anywhere (v6)\n' >"$FAKE/ufw_status"; run -y
check "existing ufw port rule left alone (not relabelled)" "! grep -q '^ufw allow 51820/udp' $FAKE/log && grep -q 'already allowed' $T/out && grep -q '^ufw route allow' $FAKE/log"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; FAKE_UFW_ERROR=1 run -y
check "ufw error: warned, setup still completes, summary says so" "[[ $RC -eq 0 ]] && grep -q 'ufw did not confirm' $T/out && grep -q 'ufw reported a problem' $T/out && ! grep -q 'ufw rules added' $T/out"

echo "== 23 lock"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; before=$(snapshot)
flock "$T/wgsetup.lock" sleep 3 & LP=$!; sleep 0.3
run -c laptop -y
check "-c refused while another run holds the lock" "[[ $RC -ne 0 ]] && grep -q 'another run' $T/out && [[ \"\$(snapshot)\" == \"$before\" ]]"
run -y
check "server setup refused too" "[[ $RC -ne 0 ]] && grep -q 'another run' $T/out"
wait $LP; run -c laptop -y
check "works once the lock is free" "[[ $RC -eq 0 ]]"

echo "== 24 ip_forward"
new_scenario; echo 1 >"$FAKE/ipfwd"; echo "net.ipv4.ip_forward=1" >"$T/sysctl.conf"; run -y
check "a foreign sysctl file is not trusted: own file created" "[[ -f $SYSCTL_DIR/99-wireguard-wg0.conf ]]"
new_scenario; FAKE_SYSTEMCTL_FAIL=1 run -y
check "rollback switches runtime forwarding back off" "[[ \$(cat $FAKE/ipfwd) == 0 ]] && grep -q 'restore ip_forward=0' $FAKE/log"
new_scenario; echo 1 >"$FAKE/ipfwd"; FAKE_SYSTEMCTL_FAIL=1 run -y
check "rollback leaves forwarding on if it was already on" "[[ \$(cat $FAKE/ipfwd) == 1 ]] && ! grep -q 'restore' $FAKE/log"

echo "== 25 interrupted while writing a key file"
new_scenario; printf '#!/bin/bash\nkill -TERM $PPID; sleep 2; exit 1\n' >"$T/bin/ln"; chmod +x "$T/bin/ln"
run -y
check "killed mid-write: no hidden temp file with a key left" "[[ $RC -ne 0 ]] && [[ -z \$(find $WG_DIR -name '.wgsetup.*') ]]"

echo "== 26 client options: split tunnel, -d none, .pub, warnings, delete now"
new_scenario; existing_wg wg0 10.8.0.1/24 51820
run -c a -a 10.8.0.0/24,192.168.50.0/24 -d none -y; CF=$WG_DIR/clients/wg0/a.conf
check "-a sets split-tunnel AllowedIPs" "grep -qx 'AllowedIPs = 10.8.0.0/24, 192.168.50.0/24' $CF"
check "-d none: no DNS line" "! grep -q '^DNS' $CF"
check ".pub file holds the client's public key" "[[ \$(cat $WG_DIR/clients/wg0/a.pub) == \$(peerline a wg0 | grep '^PublicKey' | sed 's/.*= //') ]]"
run -c b -a 'not a cidr' -y; check "bad -a refused" "[[ $RC -ne 0 ]]"
run -a 10.0.0.0/8 -y; check "-a without -c refused" "[[ $RC -ne 0 ]]"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; echo "SaveConfig = true" >>"$WG_DIR/wg0.conf"; FAKE_FWD_DROP=1 run -c a -y
check "SaveConfig = true warned" "grep -q 'SaveConfig = true' $T/out"
check "old config without FORWARD rules + DROP policy warned" "grep -q 'FORWARD policy is DROP' $T/out"
new_scenario; run -y; FAKE_FWD_DROP=1 run -c a -y
check "no FORWARD warning for a config made by this version" "! grep -q 'FORWARD policy is DROP' $T/out"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; printf '\ny\ny\n' >"$T/in"; run -c a
check "'delete now?' yes removes the client .conf, keeps .pub" "[[ $RC -eq 0 && ! -e $WG_DIR/clients/wg0/a.conf && -e $WG_DIR/clients/wg0/a.pub ]]"
printf '\ny\n\n' >"$T/in"; run -c b
check "'delete now?' Enter keeps it" "[[ -e $WG_DIR/clients/wg0/b.conf ]]"

echo "== 27 list clients"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; existing_wg wg1 10.8.1.1/24 51821
run -c laptop -n wg0 -y; run -c phone -n wg1 -y; run -l
check "-l exit 0, shows both interfaces" "[[ $RC -eq 0 ]] && grep -q '^wg0 ' $T/out && grep -q '^wg1 ' $T/out"
check "-l shows names and addresses" "grep -q 'laptop .*10.8.0.3/32' $T/out && grep -q 'phone .*10.8.1.3/32' $T/out"
check "-l marks untagged peers" "grep -q '(no name) .*10.8.0.2/32' $T/out"
check "-l shows handshake state" "grep -q 'laptop.*last handshake 0 min ago' $T/out && grep -q 'phone.*never connected' $T/out"
check "-l changes nothing" "[[ ! -e $WG_DIR/backups ]]"

echo "== 28 remove clients"
new_scenario; existing_wg wg0 10.8.0.1/24 51820
run -c laptop -y; run -c phone -y; run -c tablet -y
cp "$WG_DIR/wg0.conf" "$T/before.conf"; lpub=$(cat "$WG_DIR/clients/wg0/phone.pub")
: >"$FAKE/log"; run -r phone -y
check "-r exit 0" "[[ $RC -eq 0 ]]"
n=$(grep -n '^# Client: phone ' "$T/before.conf" | cut -d: -f1)
check "exactly phone's 5 lines removed (blank, name, [Peer], 2 keys), nothing else" "cmp -s <(awk -v a=$((n-1)) -v b=$((n+3)) 'NR<a || NR>b' $T/before.conf) $WG_DIR/wg0.conf"
check "the other peers keep their keys and IPs" "peerline laptop wg0 | grep -q '10.8.0.3/32' && peerline tablet wg0 | grep -q '10.8.0.5/32' && grep -qx 'AllowedIPs = 10.8.0.2/32' $WG_DIR/wg0.conf"
check "backup holds only phone's block (no server key)" "cmp -s <(awk -v a=$((n-1)) -v b=$((n+3)) 'NR>=a && NR<=b' $T/before.conf) \$(ls $WG_DIR/backups/wg0.phone.peer.*) && ! grep -q EXISTINGSECRET $WG_DIR/backups/*"
check "prints how to undo" "grep -q 'To undo: .*cat .*wg0.phone.peer' $T/out"
check "removed from the running interface" "grep -q '^wg set wg0 peer $lpub remove' $FAKE/log && ! grep -q '$lpub' $FAKE/peers"
check "revoked client's files deleted, nowhere else kept" "[[ ! -e $WG_DIR/clients/wg0/phone.conf && ! -e $WG_DIR/clients/wg0/phone.pub ]] && [[ \$(ls $WG_DIR/backups/) == wg0.phone.peer.* ]]"
check "no temp copy left behind" "[[ -z \$(find $WG_DIR -name '.wgsetup.*') ]]"
check "name can be reused afterwards" "run -c phone -y; [[ \$RC -eq 0 ]]"
before=$(snapshot); run -r nobody -y
check "unknown name refused, nothing changed" "[[ $RC -ne 0 ]] && grep -q 'no client named nobody' $T/out && [[ \"\$(snapshot)\" == \"$before\" ]]"
printf 'n\n' >"$T/in"; run -r laptop
check "answering n keeps the client" "[[ $RC -eq 0 ]] && grep -q Cancelled $T/out && [[ \"\$(snapshot)\" == \"$before\" ]]"
tpub=$(cat "$WG_DIR/clients/wg0/tablet.pub"); sed -i '/^# Client: /d' "$WG_DIR/wg0.conf"; run -r tablet -y
check "found by its .pub when the name comment is gone (SaveConfig)" "[[ $RC -eq 0 ]] && ! grep -qF '$tpub' $WG_DIR/wg0.conf"
cp "$WG_DIR/wg0.conf" "$T/b2.conf"; FAKE_WG_REMOVE_FAIL=1 run -r laptop -y
check "live removal fails: config restored exactly, no temp copy left" "[[ $RC -ne 0 ]] && cmp -s $T/b2.conf $WG_DIR/wg0.conf && [[ -z \$(find $WG_DIR -name '.wgsetup.*') ]]"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; existing_wg wg1 10.8.1.1/24 51821
run -c x -n wg0 -y; run -c x -n wg1 -y; run -c y -n wg1 -y
run -r x -y; check "same name on two interfaces: -y needs -n" "[[ $RC -ne 0 ]] && grep -q -- '-n' $T/out"
run -r y -y; check "only on wg1: found without -n" "[[ $RC -eq 0 ]] && ! grep -q '^# Client: y ' $WG_DIR/wg1.conf"
run -r x -n wg1 -y; check "-n picks the interface" "[[ $RC -eq 0 ]] && grep -q '^# Client: x ' $WG_DIR/wg0.conf && ! grep -q '^# Client: x ' $WG_DIR/wg1.conf"
run -l -c z; check "-l with -c refused" "[[ $RC -ne 0 ]]"

# ============================================================ regression guards
# These run the real PostUp/PostDown commands from a generated config against
# a stateful fake iptables, so the firewall behaviour itself is tested.
hook_env() {
  mkdir -p "$T/hookbin"; : >"$FAKE/ipt"
  cat >"$T/hookbin/iptables" <<'EOF'
#!/bin/bash
S=${FAKE:?}/ipt; t=filter
[[ $1 == -t ]] && { t=$2; shift 2; }
op=$1; c=$2; shift 2; r="$t $c $*"
case $op in
  -C) grep -qxF -- "$r" "$S" ;;
  -A|-I) echo "$r" >>"$S" ;;
  -D) n=$(grep -nxF -- "$r" "$S" | head -1 | cut -d: -f1); [[ -n $n ]] || exit 1; sed -i "${n}d" "$S" ;;
  *) exit 2 ;;
esac
EOF
  cat >"$T/hookbin/ufw" <<'EOF'
#!/bin/bash
[[ -n ${HOOK_UFW_ACTIVE:-} ]] || { echo "Status: inactive"; exit 0; }
if [[ -n ${HOOK_UFW_GERMAN:-} && ${LC_ALL:-} != C ]]; then echo "Status: aktiv"; else echo "Status: active"; fi
EOF
  printf '#!/bin/bash\necho "default via 192.168.1.1 dev eth0 proto dhcp"\n' >"$T/hookbin/ip"
  chmod +x "$T/hookbin/"*
}
hooks() { # hooks Up|Down IFACE
  local h
  grep "^Post$1 = " "$WG_DIR/$2.conf" | sed "s/^Post$1 = //; s/%i/$2/g" | while IFS= read -r h; do
    PATH="$T/hookbin:$T/sys" FAKE="$FAKE" bash -c "$h" || echo "HOOK FAILED: $h" >>"$FAKE/hookerr"
  done
}
nrules() { grep -c -- "$1" "$FAKE/ipt"; }

echo "== 29 firewall hooks (real commands, stateful fake iptables)"
new_scenario; run -y; hook_env
hooks Up wg0; hooks Up wg0
check "no '#' and no hard-coded or looked-up outbound interface (#5)" "! grep -q '^Post.*#' $WG_DIR/wg0.conf && ! grep -Eq '^Post.*(eth0|route show default| -o \\\"?\\\$)' $WG_DIR/wg0.conf"
check "two PostUps: each rule exactly once (#5 no pile-up)" "[[ \$(nrules '^filter FORWARD -i wg0 ') == 1 && \$(nrules '^filter FORWARD -o wg0 ') == 1 && \$(nrules '^nat POSTROUTING') == 1 ]] && [[ ! -s $FAKE/hookerr ]]"
check "FORWARD rules are not tied to an outbound interface (#5)" "grep -qxF 'filter FORWARD -i wg0 -m comment --comment wg-server-setup-wg0 -j ACCEPT' $FAKE/ipt"
hooks Down wg0
check "PostDown removes everything it added" "[[ ! -s $FAKE/ipt ]] && [[ ! -s $FAKE/hookerr ]]"
hooks Down wg0
check "PostDown twice does not fail" "[[ ! -s $FAKE/hookerr ]]"
printf '%s\n' "filter FORWARD -i wg0 -j ACCEPT" "filter FORWARD -i wg0 -o eth1 -j ACCEPT" "nat POSTROUTING -s 10.8.0.0/24 ! -d 10.8.0.0/24 -j MASQUERADE" >"$FAKE/ipt"
cp "$FAKE/ipt" "$T/user_rules"; hooks Up wg0; hooks Down wg0
check "rules someone else added (even identical but untagged) survive up/down" "cmp -s $T/user_rules $FAKE/ipt"
: >"$FAKE/ipt"; HOOK_UFW_ACTIVE=1 hooks Up wg0
check "ufw active: no FORWARD rules, NAT still added (R2-1)" "[[ \$(nrules '^filter FORWARD') == 0 && \$(nrules '^nat POSTROUTING') == 1 ]]"
: >"$FAKE/ipt"; HOOK_UFW_ACTIVE=1 HOOK_UFW_GERMAN=1 hooks Up wg0
check "ufw active with a translated ufw: still detected (#4 language)" "[[ \$(nrules '^filter FORWARD') == 0 ]]"
HOOK_UFW_ACTIVE=1 hooks Down wg0
check "PostDown with ufw active cleans up too" "[[ ! -s $FAKE/ipt ]]"
check "script's own ufw check is language-proof too (#4)" "grep -q '^ufw_active() .*LC_ALL=C ufw status' $SCRIPT"

echo "== 30 -r never leaves a copy of the server key behind (#10)"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; run -c a -y; cp "$WG_DIR/wg0.conf" "$T/b.conf"
FAKE_WG_REMOVE_KILL=1 run -r a -y
check "killed during -r: config restored exactly, no temp copy left" "[[ $RC -ne 0 ]] && cmp -s $T/b.conf $WG_DIR/wg0.conf && [[ -z \$(find $WG_DIR -name '.wgsetup.*') ]]"
run -r a -y
check "normal -r: no temp copy left, no server key in backups" "[[ $RC -eq 0 ]] && [[ -z \$(find $WG_DIR -name '.wgsetup.*') ]] && ! grep -rq EXISTINGSECRET $WG_DIR/backups"

echo "== 31 ufw: a port rule limited to some sources does not count as allowed"
new_scenario; printf 'Status: active\n\nTo  Action  From\n51820/udp                  ALLOW       203.0.113.0/24\n' >"$FAKE/ufw_status"; run -y
check "restricted existing rule: the general allow is still added" "grep -q '^ufw allow 51820/udp' $FAKE/log"

# ============================================================ round 3
echo "== 32 R3-1: which existing ufw rules count as 'already allowed'"
ufwst() { printf 'Status: active\n\nTo                         Action      From\n--                         ------      ----\n'; printf '%s\n' "$@"; }
new_scenario; ufwst "51820/udp (v6)             ALLOW       Anywhere (v6)" >"$FAKE/ufw_status"; run -y
check "IPv6-only rule does not count: IPv4 allow added" "grep -q '^ufw allow 51820/udp' $FAKE/log"
new_scenario; ufwst "51820/udp                  ALLOW OUT   Anywhere" >"$FAKE/ufw_status"; run -y
check "ALLOW OUT rule does not count" "grep -q '^ufw allow 51820/udp' $FAKE/log"
new_scenario; ufwst "51820/udp                  ALLOW       Anywhere                   # mine" >"$FAKE/ufw_status"; run -y
check "IPv4 rule with a comment counts: left alone" "! grep -q '^ufw allow 51820/udp' $FAKE/log"
new_scenario; ufwst "51820                      ALLOW IN    Anywhere" >"$FAKE/ufw_status"; run -y
check "any-protocol 'ALLOW IN' rule counts" "! grep -q '^ufw allow 51820/udp' $FAKE/log"

echo "== 33 R3-2: ufw enabled after the interface was set up"
new_scenario; run -y; echo "Status: active" >"$FAKE/ufw_status"; : >"$FAKE/log"
run -c a -y
check "-c warns that the interface's ufw rules are missing" "grep -q \"wg0's rules are missing\" $T/out"
check "-y adds the missing port and route rules" "grep -q '^ufw allow 51820/udp comment wireguard wg0' $FAKE/log && grep -q '^ufw route allow in on wg0 out on eth0 from 10.8.0.0/24' $FAKE/log"
check "client added as well" "[[ $RC -eq 0 && -f $WG_DIR/clients/wg0/a.conf ]]"
: >"$FAKE/log"; printf '\ny\nn\n' >"$T/in"; run -c b
check "answer n to the ufw question: client still added, warned, no ufw rule" "[[ $RC -eq 0 && -f $WG_DIR/clients/wg0/b.conf ]] && grep -q 'will not work until' $T/out && ! grep -q '^ufw ' $FAKE/log"
run -l
check "-l warns about both missing rules" "grep -q 'does not allow UDP 51820' $T/out && grep -q 'no route rule for wg0' $T/out"
ufwst "51820/udp                  ALLOW       Anywhere" "Anywhere on eth0            ALLOW FWD   10.8.0.0/24 on wg0" >"$FAKE/ufw_status"; : >"$FAKE/log"
run -c c -y
check "rules present: no warning, no ufw commands" "! grep -q 'rules are missing' $T/out && ! grep -q '^ufw ' $FAKE/log"
run -l
check "rules present: -l has no warning" "! grep -q WARNING $T/out"
ufwst "51820/udp                  ALLOW       Anywhere" "Anywhere on eth0            DENY FWD    10.8.0.0/24 on wg0" >"$FAKE/ufw_status"; run -l
check "a DENY route rule is not mistaken for allow" "grep -q 'no route rule for wg0' $T/out"
new_scenario; run -y; echo "Status: active" >"$FAKE/ufw_status"; : >"$FAKE/log"; before=$(snapshot)
FAKE_WG_SET_FAIL=1 run -c a -y
check "client add fails: no ufw rules added either" "[[ $RC -ne 0 ]] && ! grep -q '^ufw ' $FAKE/log && [[ \"\$(snapshot)\" == \"$before\" ]]"

echo "== 34 #4 behaviour: a translated ufw is still recognised by the script"
new_scenario; echo "Status: active" >"$FAKE/ufw_status"; FAKE_UFW_GERMAN=1 run -y
check "German ufw: still seen as active, rules offered and added" "grep -q '^ufw allow 51820/udp' $FAKE/log && grep -q '^ufw route allow' $FAKE/log"
new_scenario; ufwst "51820/udp                  ALLOW       Anywhere" >"$FAKE/ufw_status"; FAKE_UFW_GERMAN=1 run -y
check "German ufw: existing rule still recognised (LC_ALL=C)" "! grep -q '^ufw allow 51820/udp' $FAKE/log"

echo "== 35 root check (R4-2)"
new_scenario
if [[ $EUID -ne 0 ]]; then
  PATH="$T/bin:$T/sys" bash "$SCRIPT" -l >"$T/out" 2>&1 </dev/null; RC=$?
  check "outside test mode a normal user is refused" "[[ $RC -ne 0 ]] && grep -q 'run as root' $T/out"
elif command -v runuser >/dev/null && id nobody >/dev/null 2>&1; then
  cp "$SCRIPT" "$T/s.sh"; chmod 755 "$T" "$T/s.sh"
  runuser -u nobody -- bash "$T/s.sh" -l >"$T/out" 2>&1 </dev/null; RC=$?
  check "outside test mode a normal user is refused" "[[ $RC -ne 0 ]] && grep -q 'run as root' $T/out"
else
  echo "  SKIP  root check (no runuser/nobody)"
fi

echo "== 36 preshared key: off by default, -P adds one"
new_scenario; existing_wg wg0 10.8.0.1/24 51820
# a client that already has a preshared key (made by an earlier version)
printf '\n# Client: old (added by an earlier version)\n[Peer]\nPublicKey = OLDCLIENTKEY\nPresharedKey = OLDPSK\nAllowedIPs = 10.8.0.3/32\n' >>"$WG_DIR/wg0.conf"
before_srv=$(cat "$WG_DIR/wg0.conf"); : >"$FAKE/log"
run -c plain -y; CF=$WG_DIR/clients/wg0/plain.conf
check "default on an existing, running interface: exit 0, no preshared key" "[[ $RC -eq 0 ]] && ! grep -qi presharedkey $CF && ! peerline plain wg0 | grep -qi presharedkey"
check "default: plan says none, and how to add one" "grep -q 'Preshared key *none (add -P for one)' $T/out"
check "default: client file still complete" "grep -q '^PrivateKey = ' $CF && grep -q '^PublicKey = ' $CF && grep -qx 'Endpoint = 203.0.113.7:51820' $CF && grep -qx 'AllowedIPs = 0.0.0.0/0, ::/0' $CF && peerline plain wg0 | grep -q '^AllowedIPs = 10.8.0.4/32'"
check "existing client with a preshared key untouched" "[[ \"\$(head -c \${#before_srv} $WG_DIR/wg0.conf)\" == \"\$before_srv\" ]] && peerline old wg0 | grep -qx 'PresharedKey = OLDPSK'"
: >"$FAKE/log"; run -c strong -P -y; CF=$WG_DIR/clients/wg0/strong.conf
check "-P: plan says a preshared key is added" "grep -q 'Preshared key *new, added on both sides (-P)' $T/out"
check "-P: same preshared key on both sides" "[[ -n \$(grep '^PresharedKey' $CF) ]] && [[ \$(grep '^PresharedKey' $CF) == \$(peerline strong wg0 | grep '^PresharedKey') ]]"
check "-P: added live with that preshared key" "grep -q '^wg set wg0 peer .* preshared-key .* allowed-ips 10.8.0.5/32' $FAKE/log && [[ \$(awk '\$3 == \"10.8.0.5/32\" {print \$4}' $FAKE/peers) == \$(grep '^PresharedKey' $CF | sed 's/.*= //') ]]"
run -c own -P -k "$(head -c32 /dev/urandom | base64)" -y
check "-P with -k: preshared key on both sides" "[[ $RC -eq 0 ]] && grep -q '^PresharedKey' $WG_DIR/clients/wg0/own.conf && peerline own wg0 | grep -q '^PresharedKey'"
run -r plain -y
check "-r of a client without one: message does not mention a preshared key" "[[ $RC -eq 0 ]] && grep -q 'removed block is in' $T/out && ! grep -q \"holds the client's preshared key\" $T/out"
cp "$WG_DIR/wg0.conf" "$T/bs.conf"; n=$(grep -n '^# Client: strong ' "$T/bs.conf" | cut -d: -f1)
run -r strong -y
check "-r of a -P client: exactly its 6 lines removed (incl. PresharedKey)" "cmp -s <(awk -v a=$((n-1)) -v b=$((n+4)) 'NR<a || NR>b' $T/bs.conf) $WG_DIR/wg0.conf"
check "-r of a -P client: message mentions its preshared key" "[[ $RC -eq 0 ]] && grep -q \"holds the client's preshared key\" $T/out"
run -P -y
check "-P without -c refused" "[[ $RC -ne 0 ]] && grep -q 'only used with -c' $T/out"

echo
echo "== suspended client compatibility"
new_scenario; existing_wg wg0 10.8.0.1/24 51820
skey=$(head -c32 /dev/urandom | base64)
psk=$(head -c32 /dev/urandom | base64)
encoded=$(printf '# Client: laptop (added 2026-01-01 by wg-server-setup.sh)\n[Peer]\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = 10.8.0.3/32\n' "$skey" "$psk" | base64 -w0)
echo "# mcp-disabled $encoded" >>"$WG_DIR/wg0.conf"
run -l
check "list suspended client without secret" "[[ $RC == 0 ]] && grep -q 'laptop .*10.8.0.3/32 .*suspended' $T/out && ! grep -qF '$psk' $T/out"
run -c laptop -y
check "suspended name reserved" "[[ $RC != 0 ]] && grep -q suspended $T/out"
run -c other -k "$skey" -y
check "suspended key reserved" "[[ $RC != 0 ]] && grep -q 'already used' $T/out"
run -c other -i 10.8.0.3 -y
check "suspended address reserved" "[[ $RC != 0 ]] && grep -q 'already used' $T/out"
run -c other -y
check "auto allocation skips suspended address" "[[ $RC == 0 ]] && grep -q 'Address = 10.8.0.4/32' $WG_DIR/clients/wg0/other.conf"
run -r laptop -n wg0 -y
check "cannot delete suspended client" "[[ $RC != 0 ]] && grep -q suspended $T/out"
echo '# mcp-disabled invalid' >>"$WG_DIR/wg0.conf"
run -c another -y
check "malformed suspension fails closed" "[[ $RC != 0 ]] && grep -q 'invalid suspended' $T/out"

echo "== gateway entry point"
new_scenario; existing_wg wg0 10.8.0.1/24 51820
echo "Status: active" >"$FAKE/ufw_status"
gateway_run() {
  PATH="$T/bin:$T/sys" FAKE="$FAKE" WG_SETUP_TEST=1 WG_SETUP_SOURCE_ONLY=1 WG_DIR="$WG_DIR" \
    SYSCTL_DIR="$SYSCTL_DIR" bash -c 'source "$1"; shift; gateway_client "$@"' _ "$SCRIPT" "$@" >"$T/out" 2>&1
  RC=$?
}
gkey=$(head -c32 /dev/urandom | base64)
gateway_run - wg0 add tablet "$gkey" 10.8.0.9 vpn.example.com:51820
check "gateway add skips firewall probes and edits" "[[ $RC == 0 && ! -s $T/out && ! -e $FAKE/ufw-probed && -f $WG_DIR/clients/wg0/tablet.pub ]] && ! grep -Eq 'ufw (allow|route)|apt-get' $FAKE/log"
gateway_run - wg0 inventory
check "gateway inventory contains the named client" "grep -q 'tablet 10.8.0.9/32' $T/out"
gateway_run - wg0 remove tablet
check "gateway remove succeeds silently" "[[ $RC == 0 && ! -s $T/out && ! -e $WG_DIR/clients/wg0/tablet.pub ]]"
gateway_run - wg0 add laptop "" 10.8.0.5 vpn.example.com:51820
check "gateway never generates keys" "[[ $RC != 0 && ! -e $WG_DIR/clients/wg0/laptop.conf ]]"
gateway_run 1 wg0 inventory
check "gateway rejects unrelated descriptor" "[[ $RC != 0 ]]"
gateway_run - wg0 setup
check "gateway refuses server setup" "[[ $RC != 0 ]]"

echo "RESULT: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
