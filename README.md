# docker-windscribe

Dockerized headless **Windscribe CLI v2** (`windscribe-cli`) running on **Debian Trixie** without `systemd`, with configurable APT/Docker mirrors, persistent shared login/configuration in `./data`, interactive ASCII CAPTCHA login via `make login`, single-instance GOST sidecar mode (`default`), and multi-location built-in proxy profiles (`multi`).

---

## Quick Start

### Single Location + GOST Sidecar (`default` profile)

```bash
cp .env.example .env
# Edit .env to configure mirrors, version, optional credentials, and proxy settings

make build
make login          # Works before or after `make up`; saves shared session to ./data
make up             # Starts default profile (windscribe + windscribe-gost-proxy)
make servers        # Browse available locations
make connect LOC=best
make status
make test-proxy     # Verify host traffic exits through the VPN via the proxy port
```

### Multi-Location Built-in Proxies (`multi` / per-location profiles, no GOST)

Log in **once** (`make login`), then run as many locations concurrently as you need. Each multi-location container mounts `./data` read-only at `/auth`, seeds its own isolated `/data` on startup, runs Windscribe's built-in proxy on internal port `1080` (no GOST sidecar), and exposes a dedicated host port in `1081`–`1085` (`1080` remains reserved for the `default` profile):

```bash
make build
make login                    # Authenticate once into shared ./data
make up P=multi               # Start all multi-location profiles (ch, de, nl, us)
# Or pick specific locations:
make up P="ch de"             # Start only Switzerland (1081) and Germany (1082)
make ps                       # Healthy only once each VPN tunnel is connected
make status                   # Shows status for every running Windscribe container
make test-proxy               # Tests each running container's exposed proxy port
```

| Service | Profiles | Default Location | Host Port | Mode |
|---|---|---|---|---|
| `windscribe` + `windscribe-gost-proxy` | `default`, `gost` | `.env` (`WINDSCRIBE_LOCATION`) | `1080` (built-in), `3080` (GOST) | Single + GOST |
| `windscribe-ch` | `ch`, `multi`, `all` | `Lindenhof` | `1081` → `1080` | Built-in proxy |
| `windscribe-de` | `de`, `multi`, `all` | `Frankfurt` | `1082` → `1080` | Built-in proxy |
| `windscribe-nl` | `nl`, `multi`, `all` | `Tulip` | `1083` → `1080` | Built-in proxy |
| `windscribe-us` | `us`, `multi`, `all` | `New York` | `1084` → `1080` | Built-in proxy |

Multi-location services inherit `WINDSCRIBE_PROTOCOL`, `WINDSCRIBE_PROXY_MODE`, `WINDSCRIBE_FIREWALL`, `WINDSCRIBE_LAN_BYPASS`, and `WINDSCRIBE_LAN_SUBNETS` from `.env`, and can override any of them per service in `docker-compose.yml`. To add another location, copy one of the `windscribe-*` blocks in `docker-compose.yml` with a new port and `WINDSCRIBE_LOCATION`.

---

## Configuration (`.env`)

### Build & Mirrors

| Variable | Default | Description |
|---|---|---|
| `COMPOSE_PROFILES` | *(unset → `default`)* | Optional default Compose profiles used by `make up` / `make restart` when `P=` is omitted (e.g. `multi` or `ch,de`) |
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
- **Shared login across multi-location containers**: Multi-location services mount `./data` read-only at `/auth` (`WINDSCRIBE_AUTH_SEED_DIR=/auth`). On startup each container seeds its own isolated `/data` from `/auth` (refreshing automatically whenever `.machine-id` or `authHash` changes after a fresh `make login`), and copies base `windscribe_cli.conf` preferences before applying container env overrides. This avoids concurrent write/lock conflicts on `./data` while requiring only a single `make login`.
- Run `make clear-data` anytime to log out, stop all profiles, and wipe all stored credentials and settings in `./data`.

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

## CLI & Makefile Reference

All operations live in `scripts/windscribe.sh` and can be invoked either directly with `--<command>` flags or via `Makefile`:

```bash
scripts/windscribe.sh --test-proxy
scripts/windscribe.sh --protocols
scripts/windscribe.sh --up -p multi
scripts/windscribe.sh --status -s windscribe-ch
scripts/windscribe.sh --connect --loc "New York" --proto wireguard:443 -s windscribe-us
scripts/windscribe.sh --help
```

Pass `P=<profiles>` / `-p <profiles>` (comma- or space-separated, e.g. `multi`, `"ch de"`, `default`) to select Compose profiles, and `S=<service>` / `-s <service>` (e.g. `windscribe-ch`) to target a specific container.

| `Makefile` | `scripts/windscribe.sh` | Description |
|---|---|---|
| `make build` / `make build-no-cache` | `--build` / `--build-no-cache` | Build `windscribe-cli:latest` using `.env` mirrors & version |
| `make up [P=...] [S=...]` / `make stop` / `make down` / `make restart` | `--up` / `--stop` / `--down` / `--restart` | Start, stop, tear down, or restart profile(s)/service(s) (`P`/`-p` defaults to `COMPOSE_PROFILES` or `default`) |
| `make logs` / `make ps` / `make config` / `make profiles` | `--logs` / `--ps` / `--config` / `--profiles` | Follow logs, list containers, validate Compose config, or list available profiles |
| `make login` | `--login` | Interactive login into shared `./data` (works with container running or stopped; handles `.env` credentials, ASCII CAPTCHA, 2FA) |
| `make logout [FIREWALL=on] [S=...]` | `--logout [--firewall on]` | Disconnect and log out |
| `make clear-data` | `--clear-data` | Log out, stop all profiles, and delete all data in `./data` |
| `make servers [TYPE=fav\|static] [PRO=true\|false] [FILTER=US]` | `--servers [--type ...] [--pro ...] [--filter ...]` | List available Windscribe locations (filter Pro / non-Pro with `PRO`/`--pro`) |
| `make servers-ping [PRO=true\|false] [FILTER=US] [AVAILABLE=true] [SORT=ping\|name]` | `--servers-ping [--pro ...] [--filter ...] [--available] [--sort ...]` | List Windscribe servers with live host-side ping latency (fastest first by default) |
| `make status [S=...]` | `--status [-s ...]` | Show current login, connection, protocol, IP, firewall, and data usage (all running Windscribe containers when `S`/`-s` is omitted) |
| `make connect [LOC=best] [PROTO=wireguard:443] [S=...]` | `--connect [--loc ...] [--proto ...] [--static ...]` | Connect to a server (`PROTO` defaults to `WINDSCRIBE_PROTOCOL` from `.env`; empty clears it) |
| `make disconnect [S=...]` | `--disconnect [-s ...]` | Disconnect the active VPN tunnel |
| `make firewall STATE=on\|off [S=...]` | `--firewall [on\|off]` | Show or toggle Windscribe firewall |
| `make protocols` | `--protocols` | List all supported VPN protocols and their available ports |
| `make ports [PROTO=wireguard]` | `--ports [wireguard]` | List supported ports for a protocol |
| `make ip [S=...]` / `make test-proxy [S=...]` / `make test-gost` | `--ip` / `--test-proxy [--host ...]` / `--test-gost` | Check external IP or test built-in proxy ports (all running Windscribe containers when `S`/`-s` is omitted) / GOST `auto://` (`3080`) |
| `make ip-rotate [S=...]` / `make ip-fav [S=...]` / `make ip-unfav IP=... [S=...]` | `--ip-rotate` / `--ip-fav` / `--ip-unfav <IP>` | Rotate or pin/unpin VPN IP (Pro) |
| `make amneziawg` / `make keylimit MODE=keep\|delete [S=...]` | `--amneziawg` / `--keylimit <keep\|delete>` | List AmneziaWG presets / set WireGuard key limit policy |
| `make cli CMD="..." [S=...]` | `--cli <args...>` | Run any arbitrary `windscribe-cli` command |
| `make shell [SHELL_USER=windscribe\|root] [S=...]` | `--shell [--user ...]` | Open an interactive bash shell inside the container |
