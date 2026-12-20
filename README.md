# docker-windscribe

Dockerized headless **Windscribe CLI v2** (`windscribe-cli`) running on **Debian Trixie** without `systemd`, with configurable APT/Docker mirrors, persistent login/configuration in `./data`, interactive ASCII CAPTCHA login via `make login`, and Windscribe's built-in HTTP/SOCKS Proxy Gateway.

---

## Quick Start

```bash
cp .env.example .env
# Edit .env to configure mirrors, version, optional credentials, and proxy settings

make build
make login          # Works before or after `make up`; uses .env credentials if set, prompts for CAPTCHA / 2FA
make up
make servers        # Browse available locations
make connect LOC=best
make status
make test-proxy     # Verify host traffic exits through the VPN via the proxy port
```

---

## Configuration (`.env`)

### Build & Mirrors

| Variable | Default | Description |
|---|---|---|
| `DEBIAN_VERSION` | `trixie-slim` | Debian base image tag |
| `DOCKER_REGISTRY` | `docker.arvancloud.ir` | Registry prefix for `debian:<DEBIAN_VERSION>` (empty = Docker Hub) |
| `APT_REGISTRY` | `http://mirror.arvancloud.ir/debian` | Debian APT mirror root (empty = official `deb.debian.org`) |
| `WINDSCRIBE_VERSION` | `2.25.8` | Release version from [Windscribe/Desktop-App releases](https://github.com/Windscribe/Desktop-App/releases) |
| `WINDSCRIBE_ARCH` | `amd64` | `.deb` architecture (`amd64` or `arm64`) |

### Runtime & Credentials

| Variable | Default | Description |
|---|---|---|
| `TZ` | `Asia/Tehran` | Container timezone |
| `PUID` / `PGID` | `1000` / `1000` | Host UID/GID mapped to non-root `windscribe` user (cannot be `0`) |
| `WINDSCRIBE_USERNAME` | *(empty)* | Optional Windscribe username (prompted during `make login` if unset) |
| `WINDSCRIBE_PASSWORD` | *(empty)* | Optional Windscribe password (prompted during `make login` if unset) |
| `WINDSCRIBE_AUTO_CONNECT` | `true` | Auto-connect on startup/login when `WINDSCRIBE_LOCATION` is set |
| `WINDSCRIBE_LOCATION` | *(empty)* | Auto-connect location (e.g. `best`, `US`, `Toronto`, `"New York"`) |
| `WINDSCRIBE_PROTOCOL` | *(empty)* | Optional protocol / `protocol:port` used by auto-connect and `make connect` (e.g. `udp:54783`, `wireguard`, `stealth:443`) |
| `WINDSCRIBE_FIREWALL` | `off` | Firewall state applied after login (`on` or `off`) |
| `WINDSCRIBE_LAN_BYPASS` | `true` | Sets `AllowLANTraffic` so Docker bridge & host proxy access stay reachable |
| `WINDSCRIBE_LAN_SUBNETS` | `10.0.0.0/8,172.16.0.0/12,192.168.0.0/16` | Comma-separated IPv4 CIDRs routed via the Docker gateway when `WINDSCRIBE_LAN_BYPASS=true` (`none` to disable) |

### Built-in Proxy Gateway

| Variable | Default | Description |
|---|---|---|
| `WINDSCRIBE_PROXY_ENABLED` | `true` | Enable Windscribe's built-in proxy (`ShareProxyGatewayEnabled`) |
| `WINDSCRIBE_PROXY_MODE` | `SOCKS` | `SOCKS` or `HTTP` |
| `WINDSCRIBE_PROXY_PORT` | `1080` | Proxy port (`1024`–`65535`), published to the host |
| `WINDSCRIBE_PROXY_WHILE_CONNECTED` | `true` | Expose proxy only while the VPN tunnel is active |

### Multi-Protocol Proxy Sidecar (`gogost/gost:3`)

GOST shares Windscribe's network namespace and serves **HTTP**, **SOCKS4**, and **SOCKS5** on a single port using `auto://`. It uses the VPN tunnel directly, so Windscribe's built-in proxy connection limit does not apply to GOST.

| Variable | Default | Description |
|---|---|---|
| `GOST_VERSION` | `3` | `gogost/gost` image tag (prefixed with `DOCKER_REGISTRY` when set) |
| `GOST_PROXY_PORT` | `3080` | Host port mapped to the GOST `auto://` proxy sidecar (HTTP/SOCKS4/SOCKS5) |
| `GOST_DNS_RESOLVER` | `10.255.255.1` | Resolver GOST reaches through the VPN tunnel |

---

## Interactive CAPTCHA & Session Persistence

Modern `windscribe-cli` refuses to run as `root` and renders login CAPTCHAs as **ASCII art** in an interactive terminal (TTY):

- If no saved session exists during container startup, the container **stays running** cleanly without crash-looping until you authenticate.
- Run `make login` **either before or after `make up`**:
  - If the container is already running, it attaches an interactive terminal (`docker compose exec -it`).
  - If the container is stopped, it runs a temporary one-shot container (`docker compose run --rm`) that saves your authenticated session into `./data`.
  - It automatically passes `WINDSCRIBE_USERNAME` / `WINDSCRIBE_PASSWORD` from `.env` if defined (or prompts for them) and lets you solve the ASCII CAPTCHA or 2FA code directly.
- Auth tokens, CLI preferences, and `.machine-id` persist in `./data`, so container restarts and image rebuilds preserve your session without re-entering CAPTCHAs.
- Run `make clear-data` anytime to log out, stop the container, and wipe all stored credentials and settings in `./data`.

---

## Using the VPN

### 1. Via Built-in Proxy Gateway

With `WINDSCRIBE_PROXY_MODE=SOCKS` and `WINDSCRIBE_PROXY_PORT=1080`:

```bash
curl --proxy socks5h://127.0.0.1:1080 https://api.ipify.org
```

LAN devices (e.g., phones on the same network) can also connect via `<host-lan-ip>:1080` when `WINDSCRIBE_LAN_BYPASS=true` (configured by `WINDSCRIBE_LAN_SUBNETS`).

With `WINDSCRIBE_PROXY_MODE=HTTP`:

```bash
curl --proxy http://127.0.0.1:1080 https://api.ipify.org
```

With the `proxy` (`windscribe-proxy`) sidecar running (`auto://`), a single port accepts HTTP, SOCKS4, and SOCKS5:

```bash
curl --proxy socks5h://127.0.0.1:1080 https://api.ipify.org   # Built-in gateway
curl --proxy http://127.0.0.1:3080 https://api.ipify.org      # GOST auto:// (HTTP)
curl --proxy socks5h://127.0.0.1:3080 https://api.ipify.org   # GOST auto:// (SOCKS5)
```

GOST resolves hostnames through the VPN. Its kill switch allows outbound connections only through Windscribe's tunnel interfaces and allows replies to incoming proxy clients. If the tunnel goes down, the proxy port can still accept connections, but requests fail. This protection applies regardless of `WINDSCRIBE_FIREWALL` and `WINDSCRIBE_PROXY_WHILE_CONNECTED`.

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

Additional Windscribe CLI options (AmneziaWG anti-censorship presets, custom DNS, split tunneling) can be edited directly in `./data/.config/Windscribe/windscribe_cli.conf`. Changes reload automatically on save, and `windscribe-entrypoint` only updates the managed LAN-bypass and Proxy Gateway keys on boot without overwriting your custom settings.

---

## Makefile Reference

| Command | Description |
|---|---|
| `make build` / `make build-no-cache` | Build `windscribe-cli:latest` using `.env` mirrors & version |
| `make up` / `make down` / `make restart` | Start, stop, or restart the container |
| `make logs` / `make ps` / `make config` | Follow logs, check container status, or validate Compose config |
| `make login` | Interactive login (works with container running or stopped; handles `.env` credentials, ASCII CAPTCHA, 2FA) |
| `make logout [FIREWALL=on]` | Disconnect and log out |
| `make clear-data` | Log out, stop container, and delete all data in `./data` |
| `make servers [TYPE=fav\|static] [PRO=true\|false] [FILTER=US]` | List available Windscribe locations (filter Pro / non-Pro with `PRO`) |
| `make servers-ping [PRO=true\|false] [FILTER=US] [AVAILABLE=true] [SORT=ping\|name]` | List Windscribe servers with live host-side ping latency (fastest first by default) |
| `make status` | Show current login, connection, protocol, IP, firewall, and data usage |
| `make connect [LOC=best] [PROTO=wireguard:443]` | Connect to a server (`PROTO` defaults to `WINDSCRIBE_PROTOCOL` from `.env`; `PROTO=` clears it; `STATIC="City"` for static IPs) |
| `make disconnect` | Disconnect the active VPN tunnel |
| `make firewall STATE=on\|off` | Enable or disable Windscribe firewall |
| `make protocols` | List all supported VPN protocols and their available ports |
| `make ports [PROTO=wireguard]` | List supported ports for a protocol |
| `make ip` / `make test-proxy` / `make test-gost` | Check container external IP or test the built-in (`1080`) / GOST `auto://` (`3080`) proxy ports |
| `make ip-rotate` / `make ip-fav` / `make ip-unfav IP=...` | Rotate or pin/unpin VPN IP (Pro) |
| `make amneziawg` / `make keylimit MODE=keep\|delete` | List AmneziaWG presets / set WireGuard key limit policy |
| `make cli CMD="..."` | Run any arbitrary `windscribe-cli` command |
| `make shell [SHELL_USER=windscribe\|root]` | Open an interactive bash shell inside the container |
