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

### Verified download

To be sure you run exactly the reviewed version, download it from a fixed commit and check its SHA-256:

```bash
curl -fsSLo wg-server-setup.sh https://raw.githubusercontent.com/sysstemlord/wg-server-setup/1f6d2a16bf58c36bb451b00d4069444e3237bd69/wg-server-setup.sh
echo "7e8ab448c1fdbda03abf8b3c2c46c652ec6442eb76534c51d0ba6cf1cb27c88c  wg-server-setup.sh" | sha256sum -c && sudo bash wg-server-setup.sh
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
- Turns on IPv4 forwarding persistently (only if it is not already on).
- Adds NAT for the VPN subnet in the config's `PostUp`/`PostDown`, so it is active only while the interface is up.
- Enables and starts `wg-quick@wgN`.

Values you give are checked: a port in use, a subnet that overlaps a network on the server or another WireGuard interface, or an existing interface name stops the script before anything changes.

## Adding clients

```
sudo bash wg-server-setup.sh -c NAME [-n IFACE] [-k PUBKEY] [-i IP] [-e HOST[:PORT]] [-d DNS] [-y]
```

| Option | Meaning | Default |
|---|---|---|
| `-c NAME` | client name, e.g. `laptop` | required |
| `-n IFACE` | server interface to add it to | the only one; asked if there are several |
| `-k PUBKEY` | the client's own public key | asked; Enter generates a key pair |
| `-i IP` | client VPN address | next free address in the interface's subnet |
| `-e HOST[:PORT]` | endpoint the client connects to | this server's public IPv4 and the interface's port |
| `-d DNS` | DNS servers for the client | `1.1.1.1, 1.0.0.1` |

What it does:

1. Checks that a WireGuard server exists (otherwise it tells you to set one up first).
2. Adds a `[Peer]` block (tagged `# Client: NAME`) to `wgN.conf`, and adds the peer to the running interface with `wg set`, so there is no restart and no dropped connections.
3. Writes the client config to `/etc/wireguard/clients/wgN/NAME.conf` (mode 600). It sends all IPv4 traffic through the VPN and uses a preshared key on both sides.

**Two ways to handle the client's keys:**

- **Generated on the server** (default): the client config contains the private key and a QR code is shown, so the device works right away. Delete the file from the server once the device is set up; the script prints the command.
- **Your own key** (`-k`, or paste it at the prompt): the server only ever sees the public key. The client config has a `PrivateKey` placeholder for you to fill in on the device, and there is no QR code.

Duplicate client names and keys already used on the server are refused. `qrencode` is installed if needed; if that fails, the client is still added.

## Safety

- **Plan first:** every run shows exactly what it will do and asks; pressing Enter at that question means no. Questions are read from the terminal, so `curl … | sudo bash` works too. Use `-y` to accept without asking (for example in automation).
- **Nothing is overwritten:** new files are created with a method that fails if the file exists. Existing interfaces, keys and configs are never modified, except that adding a client appends to the chosen `wgN.conf`.
- **Undo on failure:** if a step fails, only this run's changes are removed (new files, its own firewall rules, the live peer, the appended config lines).
- **No terminal, no guess:** without a terminal and without `-y`, it stops and changes nothing.

## Firewall

- **ufw active:** after the plan, it asks (default yes) to add two rules: `allow PORT/udp` and a route rule that allows forwarding from the VPN to the internet. If you say no, setup still completes and warns you that clients cannot connect until those rules exist. It never enables, resets or changes ufw defaults, and never touches SSH rules.
- **firewalld active:** it does not manage firewalld and tells you what to open.
- **No firewall:** no rules are added. Remember to allow the UDP port in any cloud provider firewall too.

## Requirements

Ubuntu or Debian with `apt`, `iproute2`, run as root. IPv4 only.

## Tests

```bash
bash tests/run-tests.sh
```

The tests run the script against simulated servers (fake `ip`, `ss`, `ufw`, `systemctl`, `sysctl` and `wg`) in temporary folders. They do not touch the real network, firewall or WireGuard, so they are safe to run anywhere, and need no root.
