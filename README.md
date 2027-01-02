# docker-windscribe

Dockerized headless **Windscribe CLI v2** (`windscribe-cli`) running on **Fedora** without `systemd`, with configurable DNF/Docker mirrors, persistent login/configuration in `./data`, interactive ASCII CAPTCHA login via `make login`, and an integrated **3proxy** mixed HTTP/HTTPS + SOCKS4/SOCKS5 proxy on port `1080` with an `nftables` kill switch.

---

## Quick Start

```bash
cp .env.example .env
# Edit .env to configure mirrors, version, optional credentials, and proxy settings

make build
make login          # Authenticates via dedicated windscribe-auth container (required before `make up`)
make up             # Starts windscribe + 3proxy (refuses to start if not logged in)
make servers        # Browse available locations
make connect LOC=best
make status
make test-proxy     # Verify host HTTP & SOCKS5 traffic exits through the VPN via port 1080
```

---

## Configuration (`.env`)

### Build & Mirrors

| Variable | Default | Description |
|---|---|---|
| `FEDORA_VERSION` | `45` | Fedora base image tag |
| `DOCKER_REGISTRY` | `docker.arvancloud.ir` | Registry prefix for `fedora:<FEDORA_VERSION>` (empty = Docker Hub) |
| `FEDORA_MIRROR` | `https://mirror-fedora.pkg.shecan.ir` | Fedora DNF mirror root matching `dl.fedoraproject.org/pub/fedora/linux` (empty = official Fedora repos) |
| `WINDSCRIBE_VERSION` | `2.26.9` | Release version from [Windscribe/Desktop-App releases](https://github.com/Windscribe/Desktop-App/releases) |
| `WINDSCRIBE_ARCH` | *(auto / `TARGETARCH`)* | Optional Fedora `.rpm` architecture override (`amd64` or `arm64`; defaults to BuildKit `TARGETARCH`) |
| `WINDSCRIBE_SHA256` | *(empty)* | Optional SHA256 checksum verified against the downloaded `.rpm` during build |

### Runtime & Credentials

| Variable | Default | Description |
|---|---|---|
| `TZ` | `Asia/Tehran` | Container timezone |
| `PUID` / `PGID` | `1000` / `1000` | Host UID/GID mapped to non-root `windscribe` user (cannot be `0` or `65532`) |
| `WINDSCRIBE_USERNAME` | *(empty)* | Optional Windscribe username (prompted during `make login` if unset) |
| `WINDSCRIBE_PASSWORD` | *(empty)* | Optional Windscribe password (prompted during `make login` if unset) |
| `WINDSCRIBE_AUTO_CONNECT` | `true` | Auto-connect on startup/login when `WINDSCRIBE_LOCATION` is set |
| `WINDSCRIBE_LOCATION` | *(empty)* | Auto-connect location (e.g. `best`, `US`, `Toronto`, `"New York"`) |
| `WINDSCRIBE_PROTOCOL` | *(empty)* | Optional protocol / `protocol:port` used by auto-connect and `make connect` (e.g. `udp:54783`, `wireguard`, `stealth:443`); automatically switches to `tcp:443` when `WINDSCRIBE_PROXY` is set (explicit `tcp:<port>` is preserved) |
| `WINDSCRIBE_PROXY` | *(empty)* | Optional upstream proxy URL for Windscribe itself (`[http\|socks\|socks5]://[user:pass@]host:port`, e.g. `http://host.docker.internal:2080`); domains (including `host.docker.internal` via `host-gateway`) resolve to IPv4 on startup, automatically switching Windscribe to TCP mode (clears to `ProxyMode=None` & `ConnectionMode=Auto` when unset) |
| `WINDSCRIBE_FIREWALL` | `off` | Firewall state applied after login (`on` or `off`); sets `FirewallMode=Manual` so Windscribe does not auto-toggle it on connect/disconnect |
| `WINDSCRIBE_LAN_BYPASS` | `true` | Sets `AllowLANTraffic` so Docker bridge & host proxy access stay reachable |
| `WINDSCRIBE_LAN_SUBNETS` | `10.0.0.0/8,172.16.0.0/12,192.168.0.0/16` | Comma-separated IPv4 CIDRs routed via the Docker gateway when `WINDSCRIBE_LAN_BYPASS=true` (`none` to disable) |

### 3proxy Mixed Proxy (`auto`)

3proxy runs inside the `windscribe` container under an isolated unprivileged UID (`65532`) and serves **HTTP/HTTPS**, **SOCKS4**, and **SOCKS5** on a single port using `3proxy`'s `auto` service directive. Windscribe's built-in proxy gateway is disabled so 3proxy owns port `1080` directly without Windscribe's built-in connection cap.

| Variable | Default | Description |
|---|---|---|
| `PROXY_ENABLED` | `true` | Enable the in-container `3proxy` mixed proxy |
| `PROXY_BIND_ADDR` | `127.0.0.1` | Host bind address for the published proxy port (defaults to loopback; set `0.0.0.0` or LAN IP for LAN clients) |
| `PROXY_PORT` | `1080` | Proxy port (`1024`–`65535`), published to the host |
| `PROXY_DNS_RESOLVER` | `10.255.255.1` | DNS resolver(s) 3proxy reaches through the VPN tunnel |
| `PROXY_MAXCONN` | `512` | Maximum simultaneous connections allowed by 3proxy |

---

## Interactive CAPTCHA & Session Persistence

Modern `windscribe-cli` refuses to run as `root` and renders login CAPTCHAs as **ASCII art** in an interactive terminal (TTY):

- Authentication is isolated in a dedicated one-shot **`windscribe-auth`** Compose service (`profiles: [auth]`, `restart: "no"`, `PROXY_ENABLED=false`, `WINDSCRIBE_AUTO_CONNECT=false`, no published ports).
- Run `make login` **before `make up`**:
  - `make login` launches an ephemeral `windscribe-auth` container (`docker compose --profile auth run --rm --no-deps windscribe-auth`) that saves your authenticated session into `./data`.
  - It automatically passes `WINDSCRIBE_USERNAME` / `WINDSCRIBE_PASSWORD` from `.env` if defined (or prompts for them) and lets you solve the ASCII CAPTCHA or 2FA code directly.
  - To avoid concurrent writes to `./data`, `make login` refuses to run while `windscribe` is running (run `make logout` or `make down` first).
- `make up` checks `./data` for a saved Windscribe session and **refuses to start** `windscribe` if you are not logged in. As a defense-in-depth guard, `windscribe-entrypoint` also exits immediately before starting `3proxy` if launched directly without a valid session.
- `make logout` logs out and stops `windscribe` (or runs `windscribe-auth --logout` if `windscribe` is already stopped).
- Auth tokens, CLI preferences, and `.machine-id` persist in `./data`, so container restarts and image rebuilds preserve your session without re-entering CAPTCHAs.
- Run `make clear-data` anytime to log out, stop the container, and wipe all stored credentials and settings in `./data`.

---

## Using the VPN

### 1. Via 3proxy Mixed Proxy (Port 1080)

A single port accepts both HTTP/HTTPS and SOCKS4/SOCKS5 clients:

```bash
curl --proxy http://127.0.0.1:1080 https://api.ipify.org      # HTTP/HTTPS
curl --proxy socks5h://127.0.0.1:1080 https://api.ipify.org   # SOCKS5
```

LAN devices (e.g., phones on the same network) can also connect via `<host-lan-ip>:1080` when `PROXY_BIND_ADDR=0.0.0.0` (or your host LAN IP) and `WINDSCRIBE_LAN_BYPASS=true` (configured by `WINDSCRIBE_LAN_SUBNETS`).

3proxy resolves hostnames through the VPN via `PROXY_DNS_RESOLVER` (`10.255.255.1`). Its `nftables` kill switch (`inet proxy_kill_switch`) allows outbound traffic from UID `65532` only through Windscribe's tunnel interfaces (`tun*`, `utun420`, or OpenVPN's `0x4f56` mark) and allows replies to incoming proxy clients. If the VPN tunnel goes down, requests fail closed with zero leaks, regardless of `WINDSCRIBE_FIREWALL`.

### 2. Sharing the Tunnel with Another Container

Attach any Compose service directly to the Windscribe network namespace:

```yaml
services:
  my-app:
    image: alpine/curl
    network_mode: "service:windscribe"
    depends_on:
      windscribe:
        condition: service_healthy
```

### 3. Advanced Preferences (`windscribe_cli.conf`)

Additional Windscribe CLI options (AmneziaWG anti-censorship presets, custom DNS, split tunneling) can be edited directly in `./data/.config/Windscribe/windscribe_cli.conf`. Changes reload automatically on save, and `windscribe-entrypoint` only updates the managed LAN-bypass, built-in proxy, upstream proxy (and TCP protocol mode when `WINDSCRIBE_PROXY` is set), and (when `WINDSCRIBE_FIREWALL` is `on`/`off`) `FirewallMode` keys on boot without overwriting your custom settings.

---

## Makefile Reference

| Command | Description |
|---|---|
| `make build` / `make build-no-cache` | Build `windscribe-cli:<WINDSCRIBE_VERSION>` using BuildKit & `.env` mirrors |
| `make clean` | Remove `windscribe-cli:<WINDSCRIBE_VERSION>` |
| `make up` / `make down` / `make restart` | Start (requires prior `make login`), stop, or restart `windscribe` |
| `make logs` / `make ps` | Follow logs or check container status |
| `make config` / `make config-print` | Validate `compose.yaml` quietly / print resolved Compose config (including `windscribe-auth`) |
| `make login` | Interactive login via the dedicated `windscribe-auth` container (handles `.env` credentials, ASCII CAPTCHA, 2FA) |
| `make logout` | Disconnect, log out, and stop `windscribe` (or log out via `windscribe-auth` if stopped) |
| `make clear-data` | Log out, stop container, and delete all data in `./data` |
| `make servers [TYPE=fav\|static] [PRO=true\|false] [FILTER=US]` | List available Windscribe locations (filter Pro / non-Pro with `PRO`) |
| `make servers-ping [PRO=true\|false] [FILTER=US] [AVAILABLE=true] [SORT=ping\|name]` | List Windscribe servers with live host-side ping latency (fastest first by default) |
| `make status` | Show current login, connection, protocol, IP, firewall, and data usage |
| `make connect [LOC=best] [PROTO=wireguard:443]` | Connect to a server (`PROTO` defaults to `WINDSCRIBE_PROTOCOL` from `.env`; `PROTO=` clears it; `STATIC="City"` for static IPs) |
| `make disconnect` | Disconnect the active VPN tunnel |
| `make firewall STATE=on\|off` | Enable or disable Windscribe firewall |
| `make protocols` | List all supported VPN protocols and their available ports |
| `make ports [PROTO=wireguard]` | List supported ports for a protocol |
| `make ip` / `make test-proxy` | Check container external IP or test the 3proxy mixed proxy (`1080`, HTTP & SOCKS5) |
| `make ip-rotate` / `make ip-fav` / `make ip-unfav IP=...` | Rotate or pin/unpin VPN IP (Pro) |
| `make amneziawg` / `make keylimit MODE=keep\|delete` | List AmneziaWG presets / set WireGuard key limit policy |
| `make cli CMD="..."` | Run any arbitrary `windscribe-cli` command |
| `make shell [SHELL_USER=windscribe\|root]` | Open an interactive bash shell inside the container |
