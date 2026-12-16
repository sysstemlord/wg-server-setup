# Review suggestions for wg-server-setup.sh

Fresh review of `wg-server-setup.sh` only (README and tests were deliberately
not read). Line numbers refer to the script as of this review.

Overall: solid and defensive (plan-then-confirm, never-overwrite via
hard-link, scoped rollback, overlap/port detection, strict key validation).
The issues below are ordered by likely real-world impact.

## 1. No FORWARD rule when ufw is not active (high)

Only a NAT `MASQUERADE` rule is added (PostUp/PostDown, ~line 769). If the
`FORWARD` chain policy is `DROP` - very common when Docker is installed, or
with any other iptables/nftables firewall - clients connect but get no
internet. The plan (~line 716) says no rules are added, implying none are
needed.

Suggestion: add to PostUp/PostDown, e.g.

    PostUp = iptables -I FORWARD -i %i -o OUT_IF -j ACCEPT; iptables -I FORWARD -i OUT_IF -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    PostDown = (matching -D rules)

or at least detect `iptables -S FORWARD | grep -q '^-P FORWARD DROP'` and warn
in the plan.

## 2. IPv6 leak on clients (high)

Client config uses `AllowedIPs = 0.0.0.0/0` (line 522). On a client network
with IPv6, all IPv6 traffic bypasses the tunnel. Use
`AllowedIPs = 0.0.0.0/0, ::/0` so IPv6 is captured (and effectively
blackholed, since the server is IPv4-only) instead of leaking.

## 3. ip_forward persistence check is too loose; runtime change not rolled back (medium)

`ipfwd_ok` (line 222) passes if any scanned sysctl file contains
`ip_forward=1`, even if a later file in precedence order sets it to 0. Either
check precedence properly or simply always create the script's own
`99-wireguard-NAME.conf` when no file *named by this script* exists.

On rollback the sysctl file is removed but `sysctl -w net.ipv4.ip_forward=1`
(line 759) is not reverted. Record the previous runtime value and restore it
in `cleanup`.

## 4. ufw "already exists" detection depends on English output (medium)

Lines 777-780 check for the string `Skipping`. With a translated ufw, a
pre-existing rule is treated as newly added and then deleted on rollback -
violating the "never touch existing rules" promise. Run ufw with `LC_ALL=C`.

Also, `ufw allow PORT/udp` adds a v4 and a v6 rule; if only one pre-existed,
the output contains both `Skipping` and `Rule added (v6)`, so the new rule is
not tracked and not rolled back. Better: check `ufw status` / `ufw show added`
before adding, per rule.

## 5. Outbound interface hard-coded into PostUp/PostDown (low-medium)

`-o $OUT_IF` (lines 769-770) breaks NAT silently if the default interface
name changes (netplan change, cloud image migration). Consider omitting `-o`
(`-s SUBNET ! -d SUBNET -j MASQUERADE`) or resolving the default interface at
PostUp time. Also consider `iptables -C ... ||` before `-A` so rules do not
accumulate when PostDown never ran.

## 6. No locking (medium)

Two concurrent runs (especially two `-c` client adds) can pick the same
client IP. Worse, the client rollback truncates the server config back to its
old size (line 252), which would cut off a peer appended by the other run.
Take an exclusive lock, e.g. `exec 9>"$WG_DIR/.wg-server-setup.lock"; flock -n 9 || die ...`.

## 7. Configs with `SaveConfig = true` (low)

`wg-quick down` rewrites the file from runtime state and drops the
`# Client: NAME` comments that the duplicate-name check (line 367) relies on.
Detect `SaveConfig = true` and warn, or check duplicates against the
`clients/` directory and peer keys only.

## 8. Key handling trade-offs (low, document or improve)

- Client private key is generated on the server, stays in
  `clients/IFACE/NAME.conf` until manually deleted, and is printed as a QR
  code (may end up in scrollback / tmux/screen logs). Consider an option to
  delete the file after showing the QR, or default to asking for the
  client's public key more prominently.
- The server private key is stored twice (`NAME.key` and inside
  `NAME.conf`). Consider not writing `NAME.key`, or using
  `PostUp = wg set %i private-key /etc/wireguard/NAME.key` instead of
  embedding it.

## 9. Endpoint auto-detection (low)

`detect_endpoint` (line 291) queries third-party IP services. If they fail it
falls back to a private address with only a warning, even under `-y`, and
writes an unusable client config. Under `-y`, consider failing instead and
requiring `-e`.

## 10. Interrupted `new_file` can leave a private key in a temp file (low)

If the script is killed between `mktemp` and `rm` (lines 233-240), a hidden
`.wgsetup.XXXXXX` file containing a private key remains (mode 600). Track
the temp path globally and remove it in an EXIT trap that is installed
before key generation.

## 11. Missing features / usability

- No way to list, remove or revoke clients.
- Full tunnel only; no split-tunnel option for client `AllowedIPs`.
- The client `DNS =` line makes `wg-quick` fail on Linux clients without
  `resolvconf`/`resolvectl`; mention it in the output or make `-d none`
  possible.
