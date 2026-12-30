# wg-server-setup

One script to set up a WireGuard VPN server on Ubuntu/Debian and add clients to it.

It picks sensible values by itself, shows you a plan, and asks before it changes anything. It never overwrites existing files, and if something fails half way it undoes only what that run did. Running it again next to an existing WireGuard setup is safe: it adds a separate interface or a new client and leaves everything else alone.

## Quick start

Set up a server:

```bash
curl -fsSLo wg-server-setup.sh https://raw.githubusercontent.com/sysstemlord/wg-server-setup/main/wg-server-setup.sh
sudo bash wg-server-setup.sh
```

Add a client (repeat for each device):

```bash
sudo bash wg-server-setup.sh -c laptop
```

Then scan the QR code with the WireGuard phone app, or copy the printed config file to the device.

See and remove clients:

```bash
sudo bash wg-server-setup.sh -l
sudo bash wg-server-setup.sh -r laptop
```

### Verified download

For gateway compatibility use the pinned revision below on both the manual
and gateway paths. The quick start above tracks main, which can differ.
Avoid rolling back while clients are suspended. Older versions ignore
those reservations. The simulated suite uses a private temporary directory
per run so concurrent checks cannot delete each other’s fixtures.

To be sure you run exactly the reviewed version, download it from a fixed commit and check its SHA-256:

```bash
curl -fsSLo wg-server-setup.sh https://raw.githubusercontent.com/sysstemlord/wg-server-setup/e15c9234f19ddabf6de79a5162cae25b5465ee5e/wg-server-setup.sh
echo "b66921635d24b713b200d5b267750ae9fe49d0401034d0050defd422cdc38454  wg-server-setup.sh" | sha256sum -c && sudo bash wg-server-setup.sh
```

## Server setup

```
sudo bash wg-server-setup.sh [-p PORT] [-i ADDRESS[/PREFIX]] [-n NAME] [-y]
```

With no options, everything is chosen for you:

| What | Default | Override |
|---|---|---|
| Interface name | first free `wg0`…`wg99` | `-n wg1` |
| UDP port | first free port from 51820 | `-p 51821` |
| VPN subnet | first free `10.8.x.0/24` (then 10.9, 10.10, …) that overlaps nothing on the server | `-i 10.8.5.1/24` |

What it does:

- Installs `wireguard` and `iptables` if they are missing.
- Creates a new key pair for the interface (`/etc/wireguard/wgN.key`, `wgN.pub`) and `wgN.conf`, all mode 600.
- Turns on IPv4 forwarding and makes it persistent with its own `/etc/sysctl.d/99-wireguard-wgN.conf` (other sysctl files are not trusted, because a later one can switch it off).
- Adds NAT for the VPN subnet in the config's `PostUp`/`PostDown`, active only while the interface is up and not tied to the name of the outbound interface.
- Also in `PostUp`/`PostDown`: when ufw is **not** active at the time the interface starts, `FORWARD` accept rules for the VPN interface (plus replies), so clients get internet even when the `FORWARD` policy is `DROP` (common with Docker). When ufw is active, no such rules are added and ufw's route rule decides. Every rule is tagged `wg-server-setup-wgN`, checked before adding so it never piles up, and `PostDown` removes only those tagged rules, never rules you added yourself.
- Enables and starts `wg-quick@wgN`.

Values you give are checked: a port in use, a subnet that overlaps a network on the server or another WireGuard interface, or an existing interface name stops the script before anything changes.

### Example with every option

You rarely need these, since everything has a default. For reference:

```bash
sudo bash wg-server-setup.sh -n wg1 -p 51821 -i 10.8.5.1/24 -y
```

- `-n wg1`: name of the **new** interface (must not exist yet)
- `-p 51821`: UDP port to listen on
- `-i 10.8.5.1/24`: the server's VPN address, which also sets the subnet `10.8.5.0/24`
- `-y`: accept the plan and the ufw rules without asking

## Adding clients

```
sudo bash wg-server-setup.sh -c NAME [-n IFACE] [-k PUBKEY] [-i IP] [-e HOST[:PORT]] [-d DNS] [-a CIDRS] [-P] [-y]
```

| Option | Meaning | Default |
|---|---|---|
| `-c NAME` | client name, e.g. `laptop` | required |
| `-n IFACE` | server interface to add it to | the only one; asked if there are several |
| `-k PUBKEY` | the client's own public key | asked; Enter generates a key pair |
| `-i IP` | client VPN address | next free address in the interface's subnet |
| `-e HOST[:PORT]` | endpoint the client connects to | this server's public IPv4 and the interface's port |
| `-d DNS` | DNS servers for the client, or `none` for no DNS line | `1.1.1.1, 1.0.0.1` |
| `-a CIDRS` | split tunnel: only these networks go through the VPN, e.g. `10.8.0.0/24` | everything (`0.0.0.0/0, ::/0`) |
| `-P` | also add a preshared key on both sides (extra protection; use it only if the client supports preshared keys) | no preshared key |

What it does:

1. Checks that a WireGuard server exists (otherwise it tells you to set one up first).
2. Adds a `[Peer]` block (tagged `# Client: NAME`) to `wgN.conf`, and adds the peer to the running interface with `wg set`, so there is no restart and no dropped connections.
3. Writes the client config to `/etc/wireguard/clients/wgN/NAME.conf` (mode 600) and the client's public key to `NAME.pub`. By default all traffic goes through the VPN; IPv6 is included so it is blocked rather than leaking outside the tunnel (the server is IPv4 only). A preshared key is added only with `-P`. Clients added earlier with one keep it and keep working.

**Two ways to handle the client's keys:**

- **Generated on the server** (default): the client config contains the private key and a QR code is shown, so the device works right away. Afterwards the script offers to delete the file from the server (default no; with `-y` it prints the command instead).
- **Your own key** (`-k`, or paste it at the prompt): the server only ever sees the public key. The client config has a `PrivateKey` placeholder for you to fill in on the device, and there is no QR code.

Duplicate client names and keys already used on the server are refused. `qrencode` is installed if needed; if that fails, the client is still added.

If the server's public IP cannot be detected, an interactive run warns you; with `-y` it stops and asks for `-e`.

Linux clients need `resolvconf` or `systemd-resolved` for the `DNS` line; use `-d none` if they have neither.

### Example with every option

Again, every option has a default. For reference:

```bash
sudo bash wg-server-setup.sh \
  -c laptop \
  -n wg1 \
  -k 'xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=' \
  -i 10.8.5.20 \
  -e vpn.example.com:51821 \
  -d 9.9.9.9,149.112.112.112 \
  -a 10.8.5.0/24,192.168.1.0/24 \
  -P \
  -y
```

- `-c laptop`: client name
- `-n wg1`: the **existing** server interface to add it to
- `-k '...'`: the client's own public key, so no private key is made or stored on the server (the client file gets a placeholder instead). The key above is only an example: use the real one from the device (`wg pubkey` on Linux, or shown in the WireGuard app). Leave `-k` out to have the server generate a key pair and show a QR code.
- `-i 10.8.5.20`: the client's VPN address (must be free and inside wg1's subnet)
- `-e vpn.example.com:51821`: the endpoint the client connects to (a host name or IP, optionally with a port)
- `-d 9.9.9.9,149.112.112.112`: DNS servers for the client (`-d none` leaves out the DNS line)
- `-a 10.8.5.0/24,192.168.1.0/24`: split tunnel, so only these networks go through the VPN (default: everything)
- `-P`: add a preshared key on both sides (leave it out for clients that do not support one)
- `-y`: no questions, and any missing ufw rules are added

**Note: `-n` and `-i` depend on the mode.** `-c` (or `-r`) switches the command to client mode, and these two options change meaning with it:

| Option | Server setup (no `-c`/`-r`) | With `-c` or `-r` |
|---|---|---|
| `-n` | name of the **new** interface to create (must not exist) | the **existing** server interface to use |
| `-i` | the server's VPN address and subnet, e.g. `10.8.5.1/24` | the client's VPN address, e.g. `10.8.5.20` (`-c` only) |

Using one in the wrong sense fails safely: setup refuses an existing interface name, and `-c` refuses an interface that does not exist.

## Listing and removing clients

```
sudo bash wg-server-setup.sh -l
sudo bash wg-server-setup.sh -r NAME [-n IFACE] [-y]
```

`-l` shows every server interface with its clients: name, VPN address, key, and the last handshake (or "never connected"). Peers added by hand show as "(no name)". It changes nothing.

`-r` removes one client: it finds the interface that has it (asks if several do, or use `-n`), shows a plan, and after you confirm:

- saves just the removed `[Peer]` block to `/etc/wireguard/backups/` (the client's public key and its preshared key if it has one, no server key) and prints the one-line command to undo,
- removes exactly that client's `[Peer]` block from `wgN.conf`,
- removes the peer from the running interface (other clients stay connected),
- deletes the client's files from `clients/wgN/` (a revoked private key is useless).

If a step fails, the config is put back exactly as it was.

Configs with `SaveConfig = true` lose the `# Client:` comments when the interface stops. Names still work because they are also kept in `clients/wgN/NAME.pub`; the script warns about it.

### Example

```bash
sudo bash wg-server-setup.sh -l                    # list all clients
sudo bash wg-server-setup.sh -r laptop -n wg1 -y   # remove a client
```

## Safety

- **Plan first:** every run shows exactly what it will do and asks; pressing Enter at that question means no. Questions are read from the terminal, so `curl … | sudo bash` works too. Use `-y` to accept without asking (for example in automation).
- **Nothing is overwritten:** new files are created with a method that fails if the file exists. Existing interfaces, keys and configs are never modified, except that adding a client appends to the chosen `wgN.conf` and removing one takes out its block after saving a backup.
- **Undo on failure:** if a step fails, only this run's changes are removed (new files, its own firewall rules, the forwarding switch, the live peer, the appended config lines). An interrupted run leaves no temporary file with a key behind.
- **One run at a time:** a lock stops a second run (for example two client adds picking the same address) before it changes anything.
- **No terminal, no guess:** without a terminal and without `-y`, it stops and changes nothing.

## Firewall

- **ufw active:** after the plan, it asks (default yes) to add two rules: `allow PORT/udp` and a route rule that allows forwarding from the VPN to the internet. If you say no, setup still completes and warns you that clients cannot connect until those rules exist. It never enables, resets or changes ufw defaults, and never touches SSH rules. ufw's output is read in English whatever the system language, a port that an existing rule already allows is left as it is (its comment is not changed), a rule that partly existed before (for example only its IPv6 half) is completed but never removed on rollback (ufw may replace the existing half's comment with `wireguard wgN`; the script warns when it does), and if ufw reports an error the script warns and says so in the summary.
- **ufw enabled later:** if ufw is turned on after an interface was set up, that interface's rules are missing and the VPN stops working. `-l` warns about it, and `-c` warns and offers to add the missing rules.
- **firewalld active:** it does not manage firewalld and tells you what to open.
- **No ufw:** no ufw rules are added. The `FORWARD` and NAT rules in the config still let VPN traffic through. Remember to allow the UDP port in any cloud provider firewall too.

Like any NAT VPN without extra rules, clients can reach any network the server can route to, on any of its interfaces (its LANs, other VPN subnets). Restrict this with ufw if you need to: when ufw is active, its rules decide what VPN clients may reach.

**Docker:** when ufw is not active, the `FORWARD` accept rule for the VPN interface comes before Docker's own rules. Depending on the Docker version, VPN clients can then reach container ports that were never published: in testing they could with Docker 28.0.4 (Ubuntu 22.04 and 24.04) and could not with Docker 29.10.1. If the server runs containers that VPN clients must not reach, enable ufw (its route rules then decide) or add your own `DROP` rules for the Docker networks in the `DOCKER-USER` chain.

## Requirements

Ubuntu or Debian with `apt`, `iproute2`, run as root. IPv4 only.

## Tests

```bash
bash tests/run-tests.sh
```

The tests run the script against simulated servers (fake `ip`, `ss`, `ufw`, `systemctl`, `sysctl` and `wg`) in temporary folders. They do not touch the real network, firewall or WireGuard, so they are safe to run anywhere. They run as a normal user: in test mode the script skips its root check (outside test mode it still refuses to run without root).

### Integration tests (real system)

```bash
sudo WG_INTEGRATION_DISPOSABLE=yes bash tests/integration.sh
```

`tests/integration.sh` runs the script for real: it installs WireGuard, creates interfaces, enables ufw and changes iptables and sysctl, then checks real client traffic through a network namespace (with Docker's `FORWARD DROP` policy, with and without ufw), the firewall hooks, rollbacks, `SaveConfig = true`, removing and restoring clients, and the ufw edge cases. **Run it only on a throwaway Debian/Ubuntu VM or a CI runner**; it refuses to start without `WG_INTEGRATION_DISPOSABLE=yes`.

Both test suites run automatically on GitHub Actions for every push (`.github/workflows/tests.yml`): the unit tests, and the integration tests on Ubuntu 22.04 and 24.04. Two things are still checked by hand on a VM: a reboot, and ufw with a translated (non-English) output.

## Suspended clients

The MCP gateway temporarily disables a client by encoding its original
peer block in a `# mcp-disabled` comment. Ordinary WireGuard tools ignore
the comment. Earlier script versions could allocate that address to a new
device while the original client was offline.

Use `-l` to see suspended clients. New clients skip their addresses,
cannot reuse their names on that interface or their keys on any interface.
Restore a suspended client through the gateway before regular removal.
Malformed suspension records block allocation to avoid conflicting changes.
The encoded blocks can contain a preshared key. Protect the server config
and backups exactly as before. No gateway installation is required.

## Local gateway integration

The optional source-only function `gateway_client FD IFACE ACTION [args...]`
lets a trusted local root helper reuse client operations without redefining
the script's firewall or locking functions. Run each call in a fresh Bash
process with WG_SETUP_SOURCE_ONLY=1 and a clean environment. This is an
internal interface for a trusted wrapper. Never grant sudo access to bash
or the script to expose it.

- FD is a previously opened descriptor for /run/wg-server-setup.lock.
  The script verifies the file identity and acquires the same exclusive
  lock. Pass a dash for a standalone locked operation.
- IFACE must be an existing wg0 through wg99 server configuration.
- inventory emits active peer block rows (first line, last line, public
  key, name, allowed IPs). Suspensions are separate server comments.
- add takes name, device public key, IPv4 address and explicit endpoint.
  It cannot generate a key pair, probe or edit the firewall, or discover the endpoint
  through a public web service. The caller handles firewall readiness.
- remove takes one name. The wrapper must match the expected public key
  under the same lock before invoking removal.

Mutations skip interactive confirmation and suppress normal output.
Authentication, approval, input checks and auditing belong to the wrapper.
The normal CLI retains its existing confirmation and firewall behavior.
This interface works independently of the suspended-client listing change.

### Upgrading an existing server

Back up the previous script and the live interface's configuration in a
root-only directory. Verify the pinned SHA-256, then replace the manual
and helper copies under the shared lock. Updating the script does not
require running server initialization, restarting the interface, or
rewriting peer blocks. Query inventory first and compare the live routes
and saved configuration against the baseline. Older peer blocks without
a `# Client:` label may appear only in the live inventory; an existing
client public-key record can supply a name. Do not automatically rewrite
or adopt unlabelled peer blocks for management.

To revert, stop the gateway helper and restore the previous manual script
under the lock. An older script cannot safely manage newer suspended
records; review and reconcile those records before downgrading.
