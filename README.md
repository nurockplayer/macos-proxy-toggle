# toggle-proxy

Toggle macOS SOCKS5 proxy via SSH, or enable Tailscale exit node.

## Prerequisites

- macOS (uses `networksetup`, `lsof`)
- Tailscale (for exit node mode or connecting to remote host via Tailscale IP)
- SSH access to a remote host (for SOCKS proxy mode)
- Python 3 (used for parsing `tailscale status --json`)

## Setup

```bash
cp config.env.example config.env
# Edit config.env with your settings
```

Run `networksetup -listallnetworkservices` to find your network service name (e.g. "Wi-Fi", "Ethernet").

### SSH host setup

`HOST` in config.env should be an SSH host alias from `~/.ssh/config`. Example:

```
Host my-proxy
    Hostname 100.x.x.x
    User myuser
    IdentityFile ~/.ssh/mykey
```

For first-time SSH connection, accept the host key manually:
```bash
ssh my-proxy "echo ok"
```

## Usage

```bash
# Toggle SOCKS proxy (on → off, or off → on)
./toggle-proxy.sh socks

# Toggle Tailscale exit node
./toggle-proxy.sh exit
```

### SOCKS proxy mode

- Routes TCP traffic through an SSH SOCKS tunnel (`ssh -D`)
- Sets macOS system proxy to `127.0.0.1:1080`
- Optionally disables IPv6 while active
- Automatically detects stale connections and restarts

### Exit node mode

- Routes all traffic (TCP+UDP) through a Tailscale exit node
- Mutually exclusive with SOCKS mode

## Configuration

See `config.env.example` for all available options:

| Variable | Default | Description |
|----------|---------|-------------|
| `HOST` | — | SSH host alias (required) |
| `EXIT_NODE` | — | Tailscale exit node IP (required for exit mode) |
| `NETWORK_SERVICE` | `Wi-Fi` | macOS network service name |
| `PORT` | `1080` | SOCKS proxy port |
| `BYPASS_DOMAINS` | `*.local 169.254/16` | Proxy bypass domains (space-separated) |
| `DISABLE_IPV6` | `true` | Disable IPv6 during SOCKS proxy |
| `TAILSCALE_BIN` | `tailscale` | Path to tailscale binary |
| `TAILSCALE_UP_TIMEOUT` | `30` | Timeout (seconds) for Tailscale startup |

## License

MIT
