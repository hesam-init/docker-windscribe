# docker-windscribe

Dockerized headless **Windscribe CLI v2** (`windscribe-cli`) running on **Fedora** without `systemd`, with multi-profile support across ports **`1080`–`1085`**, a **single shared Windscribe login** in `./data/windscribe`, persisted per-service state (including WireGuard keypairs) and logs in `./data/instances/<service>/{state,logs}`, interactive ASCII CAPTCHA login via `make login`, configurable DNF/Docker mirrors, and an integrated **3proxy** mixed HTTP/HTTPS + SOCKS4/SOCKS5 proxy with an `nftables` kill switch.

---

## Quick Start

```bash
cp .env.example .env
# Edit .env to configure mirrors, version, optional credentials, and shared runtime defaults

make build
make login                # Log in ONCE into ./data/windscribe (supports ASCII CAPTCHA & 2FA)
make up                   # Starts only the `default` profile (windscribe-default on port 1080)
make up P="de nl"         # Also start Germany (1081) and Netherlands (1082)
make status               # Show status for all running profiles
make test-proxy           # Test HTTP & SOCKS5 endpoints for every running profile
```

---

## Multi-Profile Layout (`1080`–`1085`)

All six services share the same Windscribe account from `./data/windscribe` (mounted read-only) and store their own persisted WireGuard keypair/engine config and client/CLI logs in `./data/instances/<service>/{state,logs}`:

| Service / Container | Host Port | Default Location | Default Protocol | Profiles |
|---|---|---|---|---|
| `windscribe-default` *(default)* | `1080` (`${PROXY_PORT:-1080}`) | `${WINDSCRIBE_LOCATION:-Lindenhof}` (Zurich, CH) | `${WINDSCRIBE_PROTOCOL}` | `default`, `eu`, `all` |
| `windscribe-de` | `1081` | `Wurstchen` (Frankfurt, DE) | `${WINDSCRIBE_PROTOCOL}` | `de`, `eu`, `all` |
| `windscribe-nl` | `1082` | `Tulip` (Amsterdam, NL) | `${WINDSCRIBE_PROTOCOL}` | `nl`, `eu`, `all` |
| `windscribe-uk` | `1083` | `Crumpets` (London, UK) | `${WINDSCRIBE_PROTOCOL}` | `uk`, `eu`, `all` |
| `windscribe-fr` | `1084` | `Jardin` (Paris, FR) | `${WINDSCRIBE_PROTOCOL}` | `fr`, `eu`, `all` |
| `windscribe-us` | `1085` | `Empire` (New York, US) | `${WINDSCRIBE_US_PROTOCOL:-stealth:443}` | `us`, `all` |

> **WireGuard 5-Key Account Limit:** Windscribe caps each account at **5 active WireGuard keypairs**. Persisting `./data/instances/<service>/state` lets the 5 EU/default containers reuse their WireGuard keys across restarts/recreates without burning new slots, while `windscribe-us` defaults to `stealth:443` (overridable via `WINDSCRIBE_US_PROTOCOL`) so running all 6 services (`P=all`) on a single account stays within the 5-key WireGuard limit.

### Selective Startup & Teardown

- `make up` — starts only `COMPOSE_PROFILES` from `.env` if set, otherwise only the `default` profile (`windscribe-default` on port `1080`). Never starts all 6 unless requested.
- `make up P=de` — start Germany (`1081`) only.
- `make up P="default de nl"` or `make up P=default,de,nl` — start multiple profiles together.
- `make up P=eu` / `make up P=all` — start all EU profiles (`1080`–`1084`) or all 6 (`1080`–`1085`).
- `make up S=windscribe-us` — start a specific service directly.
- `make down S=windscribe-de` or `make down P=de` — stop and remove only that service/profile without touching other running proxies.
- `make down` — stop and remove all profiles.
- `make profiles` — list all available profiles.

Per-service locations, ports, and optional protocol overrides can be customized directly in `compose.yaml`.

---

## Single-Account Shared Auth (`./data/windscribe`) & Per-Instance Data (`./data/instances/<service>/{state,logs}`)

Modern `windscribe-cli` refuses to run as `root` and renders login CAPTCHAs as **ASCII art** in an interactive terminal (TTY). Running multiple containers directly on a single read-write `/data` directory risks `Windscribe2.conf.lock` race conditions and config corruption, while leaving `/data/.config/Windscribe` ephemeral causes every restart to burn a fresh WireGuard keypair against Windscribe's 5-key account limit. Shared auth and per-instance state/logs are separated cleanly:

- **`./data/windscribe`** (mounted read-write at `/data` in `windscribe-auth` and read-only at `/auth` in every proxy container): holds your single authenticated Windscribe session (`.machine-id`, `Windscribe2.conf`, baseline `windscribe_cli.conf`).
- **`./data/instances/<service>/state`** (mounted read-write at `/data/.config/Windscribe`): persists each proxy service's `Windscribe2.conf` (including its registered `wireguardConfig` keypair) across `make restart`, `make down && make up`, and same-account re-logins. On startup, `sync_shared_auth()` preserves `Windscribe2.conf` unless `authHash` or `.machine-id` changed (and carries over `wireguardConfig` when re-logging into the same `userId`), while still syncing baseline `windscribe_cli.conf` from `/auth`.
- **`./data/instances/<service>/logs`** (mounted read-write at `/data/.local/share/Windscribe/Windscribe2`): persists each service's Windscribe `client.log` / `cli.log` files (`windscribe-default`, `windscribe-de`, `windscribe-nl`, `windscribe-uk`, `windscribe-fr`, `windscribe-us`, and `windscribe-auth`).
- **`make login`**: runs a one-shot auth container against `./data/windscribe` (binding no proxy ports, so it works whether 0 or 6 proxies are running). If proxies are already running, run `make restart` so they pick up the updated session.
- **`make logout`**: stops all running proxy containers (since Windscribe invalidates the shared `authHash` server-side for all sessions) and logs out `./data/windscribe`.
- **`make clear-data`**: without `S=`, logs out, stops all containers, and wipes `./data/windscribe` + `./data/instances/*`; with `S=windscribe-de`, stops/removes that container and clears only `./data/instances/windscribe-de` while keeping `./data/windscribe` intact.

---

## Configuration (`.env`)

### Build, Mirrors & Profiles

| Variable | Default | Description |
|---|---|---|
| `FEDORA_VERSION` | `45` | Fedora base image tag |
| `DOCKER_REGISTRY` | `docker.arvancloud.ir` | Registry prefix for `fedora:<FEDORA_VERSION>` (empty = Docker Hub) |
| `FEDORA_MIRROR` | `https://mirror-fedora.pkg.shecan.ir` | Fedora DNF mirror root matching `dl.fedoraproject.org/pub/fedora/linux` (empty = official Fedora repos) |
| `WINDSCRIBE_VERSION` | `2.25.8` | Release version from [Windscribe/Desktop-App releases](https://github.com/Windscribe/Desktop-App/releases) |
| `WINDSCRIBE_ARCH` | *(auto `TARGETARCH`)* | Fedora `.rpm` architecture (`amd64` or `arm64`; auto-detected when unset) |
| `WINDSCRIBE_SHA256` | *(empty)* | Optional SHA256 checksum to verify the downloaded Windscribe `.rpm` |
| `COMPOSE_PROFILES` | *(unset -> `default`)* | Optional default comma-separated profiles for `make up` when `P=` is omitted (e.g. `default,de`) |

### Shared Runtime & Credentials

| Variable | Default | Description |
|---|---|---|
| `TZ` | `Asia/Tehran` | Container timezone |
| `PUID` / `PGID` | `1000` / `1000` | Host UID/GID mapped to non-root `windscribe` user (cannot be `0` or `65532`) |
| `WINDSCRIBE_USERNAME` | *(empty)* | Optional Windscribe username (prompted during `make login` if unset; only passed to `windscribe-auth`) |
| `WINDSCRIBE_PASSWORD` | *(empty)* | Optional Windscribe password (prompted during `make login` if unset; only passed to `windscribe-auth`) |
| `WINDSCRIBE_AUTO_CONNECT` | `true` | Auto-connect on startup when logged in and `WINDSCRIBE_LOCATION` is set |
| `WINDSCRIBE_LOCATION` | *(per service)* | Default location for `windscribe-default` (falls back to `Lindenhof`); other services set fixed locations in `compose.yaml` (`Wurstchen`, `Tulip`, `Crumpets`, `Jardin`, `Empire`) |
| `WINDSCRIBE_PROTOCOL` | *(empty)* | Optional default protocol / `protocol:port` shared by EU/default profiles and `make connect` (e.g. `udp:54783`, `wireguard:65142`, `stealth:443`) |
| `WINDSCRIBE_US_PROTOCOL` | `stealth:443` | Protocol override for `windscribe-us` so `P=all` (6 containers) stays within Windscribe's 5-key WireGuard account limit |
| `WINDSCRIBE_KEYLIMIT` | `keep` | WireGuard key limit policy applied before auto-connect (`keep` = fail safely without evicting other active keys; `delete` = evict oldest account key) |
| `WINDSCRIBE_FIREWALL` | `off` | Firewall state applied after login (`on` or `off`); sets `FirewallMode=Manual` so Windscribe does not auto-toggle it on connect/disconnect |
| `WINDSCRIBE_LAN_BYPASS` | `true` | Sets `AllowLANTraffic` so Docker bridge & host proxy access stay reachable |
| `WINDSCRIBE_LAN_SUBNETS` | `10.0.0.0/8,172.16.0.0/12,192.168.0.0/16` | Comma-separated IPv4 CIDRs routed via the Docker gateway when `WINDSCRIBE_LAN_BYPASS=true` (`none` to disable) |

### 3proxy Mixed Proxy (`auto`)

Each container runs `3proxy` internally on port `1080` under an isolated unprivileged UID (`65532`) serving **HTTP/HTTPS**, **SOCKS4**, and **SOCKS5** on a single port, published to host ports `1080`–`1085`.

| Variable | Default | Description |
|---|---|---|
| `PROXY_ENABLED` | `true` | Enable the in-container `3proxy` mixed proxy |
| `PROXY_BIND_ADDR` | `127.0.0.1` | Host bind address for ports `1080`–`1085` (defaults to loopback; set `0.0.0.0` or LAN IP for LAN clients) |
| `PROXY_DNS_RESOLVER` | `10.255.255.1` | DNS resolver(s) 3proxy reaches through the VPN tunnel |
| `PROXY_MAXCONN` | `512` | Maximum simultaneous connections allowed per container |

---

## Using the Proxies

### 1. Via 3proxy Mixed Proxy (Ports `1080`–`1085`)

Each running profile exposes a mixed HTTP/HTTPS + SOCKS4/SOCKS5 endpoint on its assigned host port:

```bash
curl --proxy http://127.0.0.1:1080 https://api.ipify.org      # windscribe-default (HTTP/HTTPS)
curl --proxy socks5h://127.0.0.1:1081 https://api.ipify.org   # windscribe-de (SOCKS5)
```

LAN devices (e.g., phones on the same network) can also connect via `<host-lan-ip>:1080`–`1085` when `PROXY_BIND_ADDR=0.0.0.0` (or your host LAN IP) and `WINDSCRIBE_LAN_BYPASS=true`.

Each container enforces an independent `nftables` kill switch (`inet proxy_kill_switch`) so `3proxy` traffic exits only through Windscribe's tunnel interfaces (`tun*`, `utun420`, or OpenVPN's `0x4f56` mark) and fails closed if the VPN tunnel drops.

### 2. Sharing a Tunnel with Another Container

Attach any Compose service to a specific profile's network namespace:

```yaml
services:
  my-app:
    image: alpine/curl
    network_mode: "service:windscribe-default"
    depends_on:
      windscribe-default:
        condition: service_healthy
```

### 3. Shared Windscribe Preferences (`windscribe_cli.conf`)

Shared CLI options (AmneziaWG presets, custom DNS, split tunneling) can be edited in `./data/windscribe/.config/Windscribe/windscribe_cli.conf`. Proxy containers sync this file on startup before applying container environment overrides, so changes apply across all services after `make restart`.

---

## Makefile Reference

| Command | Description |
|---|---|
| `make build` / `make build-no-cache` | Build `windscribe-cli:<WINDSCRIBE_VERSION>` using BuildKit & `.env` mirrors |
| `make clean` | Remove `windscribe-cli:<WINDSCRIBE_VERSION>` |
| `make up [P=...] [S=...]` | Start selected profile(s) (defaults to `COMPOSE_PROFILES` or `default` / port `1080`) |
| `make down [P=...] [S=...]` | Stop all profiles, or stop only selected `P=` / `S=` without touching others |
| `make restart [P=...] [S=...]` | Restart selected profile(s) or service(s) |
| `make logs [P=...] [S=...]` | Follow container logs (all profiles when `P` is empty) |
| `make ps [P=...] [S=...]` | List containers (all profiles when `P` is empty) |
| `make config` / `make config-print [P=...]` | Validate `compose.yaml` quietly / print resolved proxy config |
| `make profiles` | List all available Compose profiles |
| `make login` | Interactive shared login into `./data/windscribe` (handles `.env` credentials, ASCII CAPTCHA, 2FA) |
| `make logout [FIREWALL=on]` | Stop running proxies and revoke the shared session in `./data/windscribe` |
| `make clear-data [S=...]` | Wipe all auth & instances, or only `./data/instances/<S>` when `S=` is set |
| `make status [P=...] [S=...]` | Fleet check: show Windscribe status for all running services |
| `make ip [P=...] [S=...]` | Fleet check: show external IP for all running services |
| `make test-proxy [P=...] [S=...] [HOST=127.0.0.1]` | Fleet check: test HTTP & SOCKS5 endpoints for all running services |
| `make servers [S=...] [TYPE=fav\|static] [PRO=true\|false] [FILTER=US]` | List available Windscribe locations (works with or without running containers) |
| `make servers-ping [S=...] [PRO=true\|false] [FILTER=US] [AVAILABLE=true] [SORT=ping\|name]` | List Windscribe servers with live host-side ping latency (works offline once logged in) |
| `make connect [S=...] [LOC=best] [PROTO=udp:54783]` | Connect a target service (`S=` required when multiple are running) |
| `make disconnect [S=...]` | Disconnect a target service |
| `make firewall [S=...] STATE=on\|off` | Enable or disable Windscribe firewall on a target service |
| `make protocols [S=...]` / `make ports [S=...] [PROTO=wireguard]` | List supported protocols and their ports (works with or without running containers) |
| `make ip-rotate` / `make ip-fav` / `make ip-unfav IP=...` | Rotate or pin/unpin VPN IP on a target service (`S=`) |
| `make amneziawg [S=...]` / `make keylimit [S=...] MODE=keep\|delete` | List AmneziaWG presets (works without running containers) / set WireGuard key limit policy |
| `make cli [S=...] CMD="..."` | Run an arbitrary `windscribe-cli` subcommand on a target service |
| `make shell [S=...] [SHELL_USER=windscribe\|root]` | Open an interactive bash shell inside a target service |
