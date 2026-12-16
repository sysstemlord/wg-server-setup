# Review suggestions for wg-server-setup.sh

Fresh review of `wg-server-setup.sh` only (README and tests were deliberately
not read). Line numbers refer to the script as of this review.

Overall: solid and defensive (plan-then-confirm, never-overwrite via
hard-link, scoped rollback, overlap/port detection, strict key validation).
The issues below are ordered by likely real-world impact.

> **Status (Dec 16, commit ba1908e):** each item has a response below. 10 of 11 are fully fixed and #8 is partly done. 197 test checks pass. Not tested on a real kernel interface or a real ufw.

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

> **Response (fixed in ba1908e):** New servers get `FORWARD` accept rules for the interface (in, and RELATED,ESTABLISHED out) in PostUp/PostDown, so a `DROP` policy no longer blocks clients, with or without ufw. Existing configs are never rewritten, so `-c` now warns when a config has no FORWARD rules, ufw is off and the policy is `DROP`. Checked with real iptables in a network namespace.

## 2. IPv6 leak on clients (high)

Client config uses `AllowedIPs = 0.0.0.0/0` (line 522). On a client network
with IPv6, all IPv6 traffic bypasses the tunnel. Use
`AllowedIPs = 0.0.0.0/0, ::/0` so IPv6 is captured (and effectively
blackholed, since the server is IPv4-only) instead of leaking.

> **Response (fixed):** Client `AllowedIPs` defaults to `0.0.0.0/0, ::/0`, so IPv6 is captured and dropped instead of leaking. `-a CIDRS` gives a split tunnel when that is wanted.

## 3. ip_forward persistence check is too loose; runtime change not rolled back (medium)

`ipfwd_ok` (line 222) passes if any scanned sysctl file contains
`ip_forward=1`, even if a later file in precedence order sets it to 0. Either
check precedence properly or simply always create the script's own
`99-wireguard-NAME.conf` when no file *named by this script* exists.

On rollback the sysctl file is removed but `sysctl -w net.ipv4.ip_forward=1`
(line 759) is not reverted. Record the previous runtime value and restore it
in `cleanup`.

> **Response (fixed):** Took the simple route: forwarding only counts as persistent if one of the script's own `99-wireguard-*.conf` files sets it. Otherwise the script creates its own file. On rollback, the previous runtime value is put back (only if it was off before).

## 4. ufw "already exists" detection depends on English output (medium)

Lines 777-780 check for the string `Skipping`. With a translated ufw, a
pre-existing rule is treated as newly added and then deleted on rollback -
violating the "never touch existing rules" promise. Run ufw with `LC_ALL=C`.

Also, `ufw allow PORT/udp` adds a v4 and a v6 rule; if only one pre-existed,
the output contains both `Skipping` and `Rule added (v6)`, so the new rule is
not tracked and not rolled back. Better: check `ufw status` / `ufw show added`
before adding, per rule.

> **Response (fixed):** ufw now runs with `LC_ALL=C`. A rule only counts as added by this run when ufw reports added and nothing skipped. If only part existed (for example v4 skipped and v6 added), the script warns and never removes it on rollback. It does not delete half a rule, because `ufw delete` would remove both halves.

## 5. Outbound interface hard-coded into PostUp/PostDown (low-medium)

`-o $OUT_IF` (lines 769-770) breaks NAT silently if the default interface
name changes (netplan change, cloud image migration). Consider omitting `-o`
(`-s SUBNET ! -d SUBNET -j MASQUERADE`) or resolving the default interface at
PostUp time. Also consider `iptables -C ... ||` before `-A` so rules do not
accumulate when PostDown never ran.

> **Response (fixed):** NAT is now `-s SUBNET ! -d SUBNET -j MASQUERADE`, with no `-o`. Every PostUp rule is guarded with `iptables -C ... ||`, so rules never pile up, and PostDown ends in `|| true`, so `wg-quick down` never fails on a missing rule. Checked with real iptables: two PostUps add each rule once, and PostDown removes them.

## 6. No locking (medium)

Two concurrent runs (especially two `-c` client adds) can pick the same
client IP. Worse, the client rollback truncates the server config back to its
old size (line 252), which would cut off a peer appended by the other run.
Take an exclusive lock, e.g. `exec 9>"$WG_DIR/.wg-server-setup.lock"; flock -n 9 || die ...`.

> **Response (fixed):** Setup, `-c` and `-r` take an exclusive `flock` on `/run/wg-server-setup.lock` and stop before changing anything if another run holds it. If `flock` is missing, the script warns and continues. `-l` is read-only and takes no lock.

## 7. Configs with `SaveConfig = true` (low)

`wg-quick down` rewrites the file from runtime state and drops the
`# Client: NAME` comments that the duplicate-name check (line 367) relies on.
Detect `SaveConfig = true` and warn, or check duplicates against the
`clients/` directory and peer keys only.

> **Response (fixed):** Each client now also gets `clients/IFACE/NAME.pub`. Duplicate checks, `-l` and `-r` use it when the `# Client:` comment is gone, so names survive `SaveConfig = true`. `-c` also warns when the config has `SaveConfig = true`.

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

> **Response (partly done):** After showing the QR code, an interactive run now offers to delete the client file (default no; with `-y` it prints the `rm` command). Pasting your own public key stays the alternative. Not changed: the server key is still both in `NAME.key` and inside `NAME.conf`. Both are root-only (600), and moving it to `PostUp = wg set %i private-key ...` breaks `wg-quick strip` / `wg syncconf` and the usual way people read these configs.

## 9. Endpoint auto-detection (low)

`detect_endpoint` (line 291) queries third-party IP services. If they fail it
falls back to a private address with only a warning, even under `-y`, and
writes an unusable client config. Under `-y`, consider failing instead and
requiring `-e`.

> **Response (fixed):** With `-y`, if only a private address is found, the script stops and asks for `-e` before changing anything. An interactive run still shows that address with a warning in the plan, so you can cancel.

## 10. Interrupted `new_file` can leave a private key in a temp file (low)

If the script is killed between `mktemp` and `rm` (lines 233-240), a hidden
`.wgsetup.XXXXXX` file containing a private key remains (mode 600). Track
the temp path globally and remove it in an EXIT trap that is installed
before key generation.

> **Response (fixed):** The temp path is kept in a global and removed by the EXIT trap, which runs on errors, Ctrl+C and TERM. A test kills the script between writing the temp file and linking it into place, and finds nothing left. A `kill -9` still can't be cleaned up; the file would be mode 600 inside `/etc/wireguard`.

## 11. Missing features / usability

- No way to list, remove or revoke clients.
- Full tunnel only; no split-tunnel option for client `AllowedIPs`.
- The client `DNS =` line makes `wg-quick` fail on Linux clients without
  `resolvconf`/`resolvectl`; mention it in the output or make `-d none`
  possible.

> **Response (fixed):** `-l` lists every interface's clients (name, address, key, last handshake or "never connected"). `-r NAME [-n IFACE]` removes one: it backs up the config to `/etc/wireguard/backups/`, removes exactly that `[Peer]` block and the live peer, and moves the client files to `backups/` instead of deleting them. A failure restores the config. `-a CIDRS` gives a split tunnel, `-d none` omits the DNS line, and the output now mentions the `resolvconf` requirement for Linux clients.

---


> **Status (Dec 16, commit 9317718):** all four round 2 items are fixed (responses below). 203 test checks pass. Not tested on a real kernel interface or real ufw.

# Round 2 (review of commit ceebba7)

Re-read the updated script against each response above: the described fixes
are present in the code. Three new issues came from the fixes:

## R2-1. FORWARD accept rule is too broad (medium)

`PostUp = iptables -I FORWARD -i %i -j ACCEPT` (line 1041) is inserted at the
top of the FORWARD chain, before ufw's and Docker's chains. Consequences:

- With ufw active, the `ufw route allow ...` rule becomes moot and any ufw
  restriction on VPN traffic is bypassed.
- VPN clients can reach the server's LAN, other WireGuard subnets and Docker
  container IPs directly, bypassing Docker's own isolation rules.

Suggestion: restrict the rule to the outbound interface, resolved at PostUp
time (e.g. `-o $(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')`),
and/or do not add these FORWARD rules when ufw is active (let ufw's route
rule handle forwarding).

> **Response (fixed):** The FORWARD rules are now decided each time the interface starts. If ufw is active, none are added and ufw's route rule is in charge, so `ufw route deny` works again. Otherwise they only allow VPN to the current default interface (looked up at PostUp time), plus the replies. PostDown removes this interface's rules whatever the default interface was then. The hooks contain no `#`, because wg-quick would cut the line there. Checked with real iptables in a network namespace: two PostUps add each rule once, PostDown removes them all, and with ufw active nothing is added. LAN reachability is now stated in the README.

## R2-2. ufw failures are now silent (low-medium)

`out=$(LC_ALL=C ufw "$@" 2>&1) || true` (line 247): if ufw errors out, the
script continues and the summary still says "ufw rules added". Warn (or fail
and roll back) when the output contains neither `Rule added` nor `Skipping`.

> **Response (fixed):** If ufw's output has none of `Rule added`, `Rule updated` or `Skipping`, the script warns with the command it ran. The summary then says ufw reported a problem instead of "ufw rules added". Setup still completes, the same as when you decline the rules.

## R2-3. `-r` keeps secrets indefinitely (low)

Every removal stores a full copy of the server config in `backups/` (server
private key and all preshared keys), and moves the removed client's `.conf`
(client private key) there too. Nothing prunes them, so copies of the server
private key accumulate. Consider backing up only the removed `[Peer]` block,
deleting the revoked client's private key (it is useless after revocation),
or at least telling the user where the backups are and that they contain keys.

> **Response (fixed):** `-r` now saves only the removed `[Peer]` block (client public key and PSK, no server key) and prints a one-line undo command. The full config copy used to restore on failure is a temporary file, deleted when the run ends. The revoked client's `.conf` and `.pub` are deleted. Backups made by the earlier version (e.g. on your test VM) are still in `/etc/wireguard/backups/`; delete them by hand.

---

# Round 2 - VM test results (commit ceebba7)

Tested on a real system: LMDE 7 VM (Debian-based), Docker running (FORWARD
policy DROP), later with ufw enabled. The "client" was a network namespace
connected to the VM by a veth pair, so its only route to the internet was the
WireGuard tunnel. Result: **34/34 checks passed.**

Verified working:

- Server setup with `-y` installs wireguard, creates wg0, the sysctl file,
  mode-600 key/config files, enables `wg-quick@wg0`.
- Client add (`-d none`, `-e`): `AllowedIPs = 0.0.0.0/0, ::/0`, no DNS line,
  peer added live; the client reaches the internet through the tunnel
  despite Docker's FORWARD DROP policy (fix #1 confirmed).
- Restarting the interface twice: exactly 2 FORWARD rules and 1 MASQUERADE
  rule; stopping it removes them all; the client works again after restart.
- Lock: a second run is refused while the lock is held.
- `-l` shows the client with its handshake; `-r` removes it live and from the
  config, writes the backup, the client loses access, the name is reusable.
- With ufw active: setup of wg1 and a client on it work.
- Forced rollback (systemctl enable made to fail): wg2 files and temp files
  are gone, the new ufw route rule is removed, the pre-existing ufw port rule
  is kept.

## Correction to R2-1

- The ufw bypass is **confirmed**: with `ufw route insert 1 deny in on wg1`
  the client still had internet, because the PostUp `FORWARD -i %i -j ACCEPT`
  sits above ufw's chains.
- The Docker part is **withdrawn**: the VPN client could NOT reach an
  unpublished container port (172.17.0.2:8080). Docker's own rules still
  isolated it.
- Still true: VPN clients can reach the server's LAN (10.0.2.2 answered
  ping). That is normal for a NAT VPN, but worth stating in the README.

## R2-4. Pre-existing ufw rule gets relabelled (low, new)

When the port rule already exists, ufw replies `Rule updated` and replaces
the rule's comment with `wireguard wgN`. The script correctly does not delete
it on rollback, but the user's rule now carries a label pointing at an
interface that may not exist (after a rollback it never did). Anyone later
cleaning up "wireguard wgN" rules would delete the user's own rule.

Suggestion: check `ufw status` for an existing rule first and skip `ufw allow`
(and its comment) entirely when it is already there.

> **Response (fixed):** Before `ufw allow`, the script checks `ufw status` for an existing ALLOW rule for that port (udp or any protocol, v4 or v6). If there is one, it skips `ufw allow` entirely and says so, so the rule and its comment are untouched. The route rule is still added (it names the new interface).

---

# Round 2 regressions (fixed in ac2ef2c)

The round 2 fix for R2-1 reintroduced three issues fixed in round 1, plus one new problem:

- **#4 (language):** the new PostUp ran `ufw status` without `LC_ALL=C`. With a translated ufw, it would miss that ufw is active and add the FORWARD rules anyway, which is the R2-1 bypass again. Fixed in the PostUp and in the script's own `ufw_active` check (that one never had it).
- **#5 (outbound interface):** forwarding was tied to the default interface again (looked up at PostUp time). R2-1's main concern, bypassing ufw, is already solved by skipping the rules while ufw is active, and you withdrew the Docker part. So the FORWARD rules are back to interface-only (`-i wgN`, replies `-o wgN`).
- **#10 (key left in a temp file):** `-r`'s temporary full-config copy holds the server's private key. A kill right after the change, or during the copy, could leave it behind, and a half-written copy could have been restored. Now it is always removed, and only a complete copy is ever restored.
- **New, not a regression: PostDown deleted rules that weren't ours.** The pattern match in PostDown removed any `-i wgN -o X -j ACCEPT` rule, including ones you added yourself. Every rule is now tagged `wg-server-setup-wgN`, and PostDown deletes only exact tagged rules.
- Also: an existing ufw port rule now only counts as "already allowed" if it allows Anywhere.

**Why it happened:** the round 2 tests checked the config text, not what the hooks do, and nothing checked the round 1 guarantees against the new code. New tests run the real PostUp/PostDown commands against a stateful fake iptables. They cover no pile-up, full cleanup, your own rules surviving, ufw active in English and German, no interface name, and the `-r` temp copy. These checks fail on the round 2 script and pass now (214 checks). The same hooks were also run with real iptables in a network namespace.

---

# Round 3 - full VM test of ac2ef2c (the pinned, SHA-verified version)

Fresh VM (snapshot restored), LMDE 7, Docker running (FORWARD policy DROP),
ufw enabled part way through. Server = the VM; clients = a network namespace
whose only way to the internet is the tunnel, plus a second LAN in another
namespace. Three runs plus a reboot:

- Run A (core flows): 86/89. The 3 failures were test-harness issues, not
  the script: Docker had already set `ip_forward=1`, so "restored to 0" was
  the wrong expectation; a firewall-rules diff after rollback could not be
  reproduced (re-run twice, with and without ufw: byte-identical), most
  likely Docker still adding its own rules right after it started.
- Run B (what tests/run-tests.sh only checks with fakes, items 1-11 below):
  69/70, one real bug (R3-1).
- Reboot: see R3-2.

Verified on the real system, beyond the earlier rounds:

- No terminal and no `-y`: refuses. Enter / EOF at the plan: cancelled,
  nothing installed. `yes` / `Y` proceed. Firewall question: Enter = yes;
  `n` completes with the "VPN will not work" warning and no ufw rule.
- Rollback on a fresh system leaves no files, temp files, enabled unit or
  firewall changes; with forwarding at 0 beforehand (Docker stopped) it is
  switched back to 0 and the sysctl file is removed.
- Tagged hooks: no pile-up over restarts, stop removes only tagged rules,
  untagged user rules (identical ones too) survive.
- With ufw active: no FORWARD rules are added and `ufw route deny in on wgN`
  is honoured; an existing port rule keeps its own comment; an `ALLOW OUT`
  rule or a rule limited to one source does not count as allowed, and
  rollback keeps it; a ufw error gives the warning and the summary line.
- Clients: interactive add + "delete now" yes; `-k` own key; `-a` split
  tunnel (VPN subnet reachable, no internet via tunnel); `-e hostname` and
  `hostname:port` connect; endpoint auto-detection finds the real public IP;
  with the lookup blocked, `-y` refuses and asks for `-e`, interactive warns.
- Client add when the live `wg set` fails: config byte-identical, no files,
  live peers unchanged. Client added while the interface is down is loaded
  when it starts and works.
- `SaveConfig = true` with the real `wg-quick` rewrite: comments are lost,
  but `-l` still shows names, duplicate names are still refused, the client
  works, `-r` removes it and it does not come back after a restart.
- `-r`: only the peer block is backed up (no server key), client files are
  deleted, the printed undo command really restores the client, a failed
  removal restores the config byte-identical.
- Several interfaces: `-c -y` without `-n` refused; same client name on two
  interfaces allowed; `-r -y` then needs `-n`; interactive choice works.
- Existing interfaces: an orphan `wg2.key` makes it pick wg3, next free port,
  a subnet used by a real route is skipped, wg0/wg1 stay byte-identical;
  `-i` overlapping the server's LAN is refused.
- The 9 refusal cases (duplicate name/key, taken/outside IP, bad key, port in
  use, overlapping subnet, existing interface name, `-k` without `-c`) all
  refuse and create nothing.

Not tested: the language fix - this VM has no ufw translations installed
(German and French locales print English), so `LC_ALL=C` was not exercised.

## R3-1. A v6-only ufw rule counts as "already allowed" (medium, real bug)

`ufw_port_allowed` (line 262) matches `^PORT(/udp)?( \(v6\))?\s+ALLOW...`,
so a line like `51850/udp (v6)   ALLOW   Anywhere (v6)` makes the script skip
`ufw allow` ("UDP 51850 is already allowed..."). IPv4 is then blocked and
clients get no handshake at all. Confirmed: no handshake; after adding the
IPv4 rule by hand, the client handshook immediately. The unit test's fake
ufw never produces this case.

Fix: require the IPv4 line (no `(v6)`), e.g.
`grep -qE "^$1(/udp)?[[:space:]]+ALLOW( IN)?[[:space:]]+Anywhere([[:space:]]|$)"`
(and make sure `Anywhere (v6)` cannot match).

> **Response (fixed in 562f1cc):** `ufw_port_allowed` now only counts an IPv4 line: `^PORT(/udp)? ALLOW( IN)? Anywhere`, followed by the end of the line or a `#` comment. `(v6)` lines, `ALLOW OUT` and rules limited to some sources no longer count. Tests cover v6-only, ALLOW OUT, a commented IPv4 rule and any-protocol `ALLOW IN`. The matching was also checked against real `ufw status` output in a network namespace.

## R3-2. Enabling ufw after setup silently kills that interface (medium)

Interface set up while ufw was inactive -> no ufw rules for it. After ufw is
enabled (here: followed by a reboot), that VPN is dead: ufw blocks its UDP
port (not even a handshake), and the PostUp hook now adds no FORWARD rules
because ufw is active. An interface set up while ufw was active (wg1) kept
working. `-c` on the dead interface adds the client without any warning.

Suggestion: in `-c` (and `-l`), when ufw is active, check that the
interface's port is allowed and a route rule `in on wgN` exists; if not,
warn and offer to add them (same two rules as at setup).

> **Response (fixed):** When ufw is active, `-c` checks the interface's port rule and its route rule (`ALLOW FWD ... on wgN`; a `DENY FWD` does not count). If either is missing, the plan warns and lists the commands, then asks "Also add the missing ufw rules?" (default yes, `-y` accepts). The rules are added only after the client is in. A ufw problem then only warns, and a failed client add touches no ufw rules. `-l` prints a warning with the fix command for each interface with missing rules. The route rule names the default interface, the same as at setup.

## R3-3. README understates what clients can reach (low)

README: "clients can reach whatever the server reaches through its default
interface, including its own LAN on that interface". In the test a client
also reached a LAN on a separate, non-default interface (192.168.88.2),
because `FORWARD -i wgN -j ACCEPT` and the MASQUERADE rule are not limited to
an outbound interface. Either reword the README ("any network the server can
route to, on any interface") or limit the rules - the README is the cheaper
fix, since R2-1's main concern (ufw bypass) is already solved.

> **Response (fixed):** I reworded the README instead of limiting the rules. It now says clients can reach any network the server can route to, on any of its interfaces, and that ufw decides when it is active.

## Round 3: re-check of every earlier item (commit 562f1cc)

Every earlier item was checked against the final code by a behavioural test in `tests/run-tests.sh` (section numbers in brackets). All 229 checks pass:

| Item | Checked by |
|---|---|
| #1 forwarding with FORWARD DROP | real PostUp/PostDown on a stateful fake iptables [29] |
| #2 no IPv6 leak | client AllowedIPs `0.0.0.0/0, ::/0` [12] |
| #3 ip_forward | foreign sysctl file not trusted, runtime restored on rollback [24] |
| #4 language | ufw run with LC_ALL=C [22]; a German ufw is still detected by the script [34] and by PostUp [29] |
| #5 no interface name in hooks, no pile-up | [29] |
| #6 lock | [23] |
| #7 SaveConfig | warning [26], names via `.pub` after comments are gone [28] |
| #8 delete the client file now | [26] |
| #9 `-y` without a public IP | [18] |
| #10 no key left in temp files | killed while writing [25], killed during `-r` [30] |
| #11 `-l`, `-r`, `-a`, `-d none` | [26] [27] [28] |
| R2-1 no FORWARD rules while ufw is active | [29] |
| R2-2 ufw error warned | [22] |
| R2-3 `-r` keeps only the peer block | [28] [30] |
| R2-4 existing ufw rule untouched | [22] [32] |
| Regressions: tagged rules only, user rules survive | [29] |
| R3-1, R3-2 | [32] [33] |

The new round 3 checks fail on ac2ef2c and pass now. Also checked with the real tools in a network namespace: the hooks with real iptables, and the ufw status matching and `Rule added` / `Rule updated` handling with real ufw. Not tested: a real kernel WireGuard interface, and a translated ufw (none is installed here either).

---

# Round 4 - VM check of 562f1cc, and one fix (commit 9d0cddd)

Real VM, state left by round 3 (wg0 dead because ufw was enabled after its
setup, wg7 set up with the firewall rules declined). The pinned download's
SHA-256 matches and equals `main`.

Confirmed on the real system:

- R3-2: `-l` flags wg0 (port and route rule missing) and wg6/wg7 with the
  exact fix commands, and does not flag interfaces whose rules exist (also a
  port rule with a user comment). `-c` on wg0 warns, adds both rules with
  `-y`, and the old client that was dead works again (new client too).
  Declining interactively: warns, adds no rule, client still added.
- R3-1: with only the IPv6 half of the port rule, the IPv4 rule is now added;
  the client handshakes and has internet.

## R4-1. "Rule updated" counted as new: rollback deleted the user's rule (fixed here)

With only the IPv6 half present but with another comment, `ufw allow PORT/udp
comment ...` answers `Rule added` + `Rule updated (v6)`. `ufw_add` only
treated `Skipping` as "already existed", so `UFW_NEW=1`, and a rollback ran
`ufw delete allow PORT/udp`, which removed the user's pre-existing IPv6 rule.
Confirmed with real ufw: after a failed run, the `# mine6` rule was gone.

Fixed directly in 9d0cddd (small and certain): `ufw_add` treats `Rule updated`
like `Skipping` (the part existed before, so it is never removed on
rollback), and warns that ufw replaced the existing rule's comment. New check
in `tests/run-tests.sh` section 22; it fails on 562f1cc and passes now (230/230).
Re-checked with real ufw: after a failed run the user's IPv6 rule is still
there; the newly added IPv4 half also stays, as the README already promises
for partly existing rules. README updated to mention the comment change.

## R4-2. The tests need root (README said they do not)

`tests/run-tests.sh` fails almost everything as a normal user (89 passed,
140 failed), because the script exits with "run as root" even in test mode.
As root, everything passes. README now says to run them with `sudo`. If you
prefer tests without root, skip the `EUID` check when `WG_SETUP_TEST` is set
(the tests never touch the real system anyway).

> **Response (fixed in 2b04404):** The script now skips its root check only when `WG_SETUP_TEST` is set. Outside test mode it still refuses to run without root, and a new check (section 35) confirms that: it runs the script as a normal user without test mode and expects "run as root". The README says `bash tests/run-tests.sh` again, with no sudo. Full suite: 231/231 as root and 231/231 as a normal user.

---

# Round 5 - integration tests and CI (commits c71db51 onward)

Added `tests/integration.sh` (real system, disposable VM or CI only) and
`.github/workflows/tests.yml` (unit tests + integration tests on Ubuntu 22.04
and 24.04 on every push). `tests/run-tests.sh` is unchanged. Integration
result: 123/123 on a fresh LMDE 7 VM (Docker 29.10.1), and on the GitHub
runners everything except the point below.

## R5-1. VPN clients can reach unpublished Docker ports (documented, not changed)

When ufw is not active, PostUp inserts `FORWARD -i wgN -j ACCEPT` at the top
of the FORWARD chain, before Docker's chains, so Docker's isolation rule
(`DOCKER ! -i docker0 -o docker0 -j DROP`) is never reached. With Docker
28.0.4 (GitHub runners, Ubuntu 22.04 and 24.04) a VPN client reached an
unpublished container port; with Docker 29.10.1 (the VM) it did not. This
reverses the withdrawal of the Docker part of R2-1, which was based only on
the VM.

Decision (owner): document it, do not change the rules. The README now says
so and gives the ways to restrict it (ufw, or DROP rules in `DOCKER-USER`).
The integration test reports the result as a NOTE instead of failing.

A possible code fix if it is wanted later: append the two FORWARD rules
(`-A`) instead of inserting them, so they come after Docker's chains; the
trade-off is a server with its own catch-all REJECT at the end of FORWARD,
where VPN forwarding would then be blocked.
