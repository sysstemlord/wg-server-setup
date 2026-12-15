#!/usr/bin/env bash
# Test harness: runs wg-server-setup.sh against fake machines (fake ip/ss/ufw/
# systemctl/sysctl/wg). No real network, firewall or WireGuard is touched.
set -uo pipefail
SCRIPT=${1:-$(cd "$(dirname "$0")/.." && pwd)/wg-server-setup.sh}
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1   [$2]"; fi; }

# ---- scenario builder -------------------------------------------------------
new_scenario() {
  T=$(mktemp -d /tmp/wgtest.XXXXXX)
  mkdir -p "$T/wg" "$T/sysctl.d" "$T/fake" "$T/bin"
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
if [[ $1 == status ]]; then cat "$F/ufw_status"; exit 0; fi
echo "ufw $*" >>"$F/log"
if [[ -n ${FAKE_UFW_EXISTING:-} && "$*" == *"$FAKE_UFW_EXISTING"* ]]; then echo "Skipping adding existing rule"; else echo "Rule added"; fi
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
  *) echo "fake sysctl: unhandled: $*" >&2; exit 1 ;;
esac
EOF
  cat >"$T/bin/wg" <<'EOF'
#!/bin/bash
case "$1" in
  genkey) head -c32 /dev/urandom | base64 ;;
  pubkey) read -r k; printf '%s' "$k" | sha256sum | cut -c1-43 | tr -d '\n'; echo "=" ;;
  show) [[ $2 == interfaces ]] && cat "${FAKE:?}/links" ;;
esac
EOF
  cat >"$T/bin/iptables" <<'EOF'
#!/bin/bash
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
  PATH="$T/bin:/usr/bin:/bin" FAKE="$FAKE" WG_SETUP_TEST=1 WG_DIR="$WG_DIR" \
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
check "NAT rule scoped to subnet and out interface" "grep -q 'PostUp = iptables -t nat -A POSTROUTING -s 10.8.0.0/24 -o eth0 -j MASQUERADE' $WG_DIR/wg0.conf"
check "ip forwarding file created (644)" "[[ \$(stat -c %a $SYSCTL_DIR/99-wireguard-wg0.conf) == 644 ]]"
check "service enabled" "grep -q 'systemctl enable --now wg-quick@wg0' $FAKE/log"
check "no ufw commands (ufw inactive)" "! grep -q '^ufw ' $FAKE/log"
check "installed wireguard? (fake wg present, so no)" "! grep -q 'install' $FAKE/log"
check "no leftover temp files" "[[ -z \$(find $WG_DIR $SYSCTL_DIR -name '.wgsetup.*') ]]"
check "output says no firewall rules added" "grep -q 'no active ufw' $T/out"

# ---- 2 existing wg0: auto picks wg1, nothing of wg0 changes -----------------
echo "== 2 existing wg0 on 51820 / 10.8.0.1/24"
new_scenario; existing_wg wg0 10.8.0.1/24 51820; echo 1 >"$FAKE/ipfwd"
echo "net.ipv4.ip_forward=1" >"$T/sysctl.conf"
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
PATH="$T/bin:/usr/bin:/bin" FAKE="$FAKE" WG_SETUP_TEST=1 WG_DIR="$WG_DIR" SYSCTL_DIR="$SYSCTL_DIR" SYSCTL_SCAN="$SYSCTL_DIR" WG_SETUP_INPUT=/nonexistent/tty bash "$SCRIPT" >"$T/out" 2>&1 </dev/null; RC=$?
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
check "same result either order" "[[ \"$a1\" == \"$a2\" ]] && [[ -n \"$a1\" ]]"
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
PATH="$T/bin:/usr/bin:/bin" FAKE="$FAKE" WG_SETUP_TEST=1 WG_DIR="$WG_DIR" SYSCTL_DIR="$SYSCTL_DIR" SYSCTL_SCAN="$SYSCTL_DIR" WG_SETUP_INPUT="$T/in" bash "$SCRIPT" -y >"$T/out" 2>&1 </dev/null; RC=$?
check "wg missing: plan lists package install, apt-get called, then fails safely at keygen (no fake wg)" "grep -q 'install wireguard' $T/out && grep -q 'apt-get install' $FAKE/log && [[ -z \$(ls $WG_DIR) ]]"

echo
echo "RESULT: $PASS passed, $FAIL failed"
rm -rf /tmp/wgtest.* 2>/dev/null
[[ $FAIL -eq 0 ]]
