#!/usr/bin/env bash
# Host-side management CLI for docker-windscribe (used directly or via Makefile).
# Run `scripts/windscribe.sh --help` for all subcommand flags and options.
set -Eeuo pipefail

SCRIPT_PATH=$(readlink -f "${BASH_SOURCE[0]}")
SCRIPT_DIR=$(dirname "$SCRIPT_PATH")
PROJECT_DIR=$(dirname "$SCRIPT_DIR")
ENV_FILE="${PROJECT_DIR}/.env"
COMPOSE_FILE="${PROJECT_DIR}/docker-compose.yml"
DOCKER_DIR="${PROJECT_DIR}/docker"

export PWD="$PROJECT_DIR"

# Safely read a single non-secret key from .env without sourcing it so passwords
# containing `#` or `$` are never evaluated by the shell.
env_val() {
	local key=$1
	[[ -f $ENV_FILE ]] || return 0
	awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); sub(/\r$/, ""); print; exit }' "$ENV_FILE"
}

trim() {
	local s=$1
	s="${s#"${s%%[![:space:]]*}"}"
	s="${s%"${s##*[![:space:]]}"}"
	printf '%s' "$s"
}

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

# ── Defaults loaded from environment or .env ──────────────────────────────────
DEBIAN_VERSION=${DEBIAN_VERSION:-$(trim "$(env_val DEBIAN_VERSION)")}
DEBIAN_VERSION=${DEBIAN_VERSION:-trixie-slim}
DOCKER_REGISTRY=${DOCKER_REGISTRY-$(trim "$(env_val DOCKER_REGISTRY)")}
APT_REGISTRY=${APT_REGISTRY-$(trim "$(env_val APT_REGISTRY)")}
WINDSCRIBE_VERSION=${WINDSCRIBE_VERSION:-$(trim "$(env_val WINDSCRIBE_VERSION)")}
WINDSCRIBE_VERSION=${WINDSCRIBE_VERSION:-2.25.8}
WINDSCRIBE_ARCH=${WINDSCRIBE_ARCH:-$(trim "$(env_val WINDSCRIBE_ARCH)")}
WINDSCRIBE_ARCH=${WINDSCRIBE_ARCH:-amd64}
WINDSCRIBE_PROXY_MODE=${WINDSCRIBE_PROXY_MODE:-$(trim "$(env_val WINDSCRIBE_PROXY_MODE)")}
WINDSCRIBE_PROXY_MODE=${WINDSCRIBE_PROXY_MODE:-SOCKS}
WINDSCRIBE_PROXY_PORT=${WINDSCRIBE_PROXY_PORT:-$(trim "$(env_val WINDSCRIBE_PROXY_PORT)")}
WINDSCRIBE_PROXY_PORT=${WINDSCRIBE_PROXY_PORT:-1080}
GOST_PROXY_PORT=${GOST_PROXY_PORT:-$(trim "$(env_val GOST_PROXY_PORT)")}
GOST_PROXY_PORT=${GOST_PROXY_PORT:-3080}
WINDSCRIBE_PROTOCOL=${WINDSCRIBE_PROTOCOL-$(trim "$(env_val WINDSCRIBE_PROTOCOL)")}
COMPOSE_PROFILES_ENV=${COMPOSE_PROFILES:-$(trim "$(env_val COMPOSE_PROFILES)")}

export DEBIAN_VERSION DOCKER_REGISTRY APT_REGISTRY WINDSCRIBE_VERSION WINDSCRIBE_ARCH

IMAGE=${IMAGE:-windscribe-cli:latest}
COMPOSE_PROJECT=${COMPOSE_PROJECT:-docker-windscribe}
DEFAULT_PROFILE=${DEFAULT_PROFILE:-default}
AUTH_SERVICE="windscribe"

if [[ -n ${COMPOSE_BIN:-} ]]; then
	read -r -a COMPOSE_BASE <<<"$COMPOSE_BIN"
elif docker compose version >/dev/null 2>&1; then
	COMPOSE_BASE=(docker compose)
else
	COMPOSE_BASE=(docker-compose)
fi
COMPOSE_CMD=("${COMPOSE_BASE[@]}" -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE")

EXEC_TTY=()
if [[ ! -t 0 ]]; then
	EXEC_TTY=(-T)
fi

# ── Parsed CLI state ──────────────────────────────────────────────────────────
ACTION=""
PROFILES=()
SERVICES=()
BUILD_ARGS=${ARGS:-}
LOC=""
PROTO=""
PROTO_SET=0
STATIC=""
TYPE=""
FILTER=""
PRO=""
AVAILABLE=""
SORT="ping"
COUNT="2"
TIMEOUT="2"
WORKERS="50"
STATE=""
FIREWALL_ARG=""
MODE=""
IP_ADDR=""
HOST="127.0.0.1"
CMD_STR=""
CLI_ARGS=()
SHELL_USER="windscribe"

set_action() {
	local next=$1
	if [[ -n $ACTION && $ACTION != "$next" ]]; then
		die "Multiple actions specified (--${ACTION} and --${next}). Specify one action per invocation."
	fi
	ACTION=$next
}

add_profiles() {
	local raw=${1//,/ }
	local p
	for p in $raw; do
		[[ -n $p ]] && PROFILES+=("$p")
	done
}

add_services() {
	local raw=${1//,/ }
	local s
	for s in $raw; do
		[[ -n $s ]] && SERVICES+=("$s")
	done
}

# Build profile flag arrays matching docker-vpn-socks / Makefile semantics.
build_profile_flags() {
	local mode=$1 # all | up | default
	PROFILE_FLAGS=()

	if [[ $mode == "default" ]]; then
		PROFILE_FLAGS=(--profile "$DEFAULT_PROFILE")
		return 0
	fi

	if ((${#PROFILES[@]} > 0)); then
		local p
		for p in "${PROFILES[@]}"; do
			PROFILE_FLAGS+=(--profile "$p")
		done
		return 0
	fi

	if [[ $mode == "up" ]]; then
		if ((${#SERVICES[@]} > 0)); then
			PROFILE_FLAGS=(--profile default --profile multi --profile all)
		elif [[ -z $COMPOSE_PROFILES_ENV ]]; then
			PROFILE_FLAGS=(--profile "$DEFAULT_PROFILE")
		fi
	else
		PROFILE_FLAGS=(--profile default --profile multi --profile all)
	fi
}

compose_all() {
	local PROFILE_FLAGS=()
	build_profile_flags all
	"${COMPOSE_CMD[@]}" "${PROFILE_FLAGS[@]}" "$@"
}

compose_up_flags() {
	local PROFILE_FLAGS=()
	build_profile_flags up
	"${COMPOSE_CMD[@]}" "${PROFILE_FLAGS[@]}" "$@"
}

running_ws_services() {
	compose_all ps --status running --services 2>/dev/null | grep -vx 'windscribe-gost-proxy' || true
}

resolve_target_services() {
	TARGET_SERVICES=()
	if ((${#SERVICES[@]} > 0)); then
		TARGET_SERVICES=("${SERVICES[@]}")
	else
		local svc
		while IFS= read -r svc; do
			[[ -n $svc ]] && TARGET_SERVICES+=("$svc")
		done < <(running_ws_services)
	fi

	if ((${#TARGET_SERVICES[@]} == 0)); then
		die "No running Windscribe containers found. Start one with 'windscribe.sh --up' or 'windscribe.sh --up -p multi'."
	fi
}

resolve_any_service() {
	RESOLVED_SVC=""
	if ((${#SERVICES[@]} > 0)); then
		RESOLVED_SVC=${SERVICES[0]}
		return 0
	fi

	local running
	running=$(running_ws_services)
	if printf '%s\n' "$running" | grep -qx "$AUTH_SERVICE"; then
		RESOLVED_SVC=$AUTH_SERVICE
	else
		RESOLVED_SVC=$(printf '%s\n' "$running" | head -n 1)
	fi

	[[ -n $RESOLVED_SVC ]] || die "No running Windscribe containers found. Start one with 'windscribe.sh --up' or 'windscribe.sh --up -p multi'."
}

resolve_single_service() {
	RESOLVED_SVC=""
	if ((${#SERVICES[@]} > 0)); then
		RESOLVED_SVC=${SERVICES[0]}
		return 0
	fi

	local running=() svc
	while IFS= read -r svc; do
		[[ -n $svc ]] && running+=("$svc")
	done < <(running_ws_services)

	if ((${#running[@]} == 0)); then
		die "No running Windscribe containers found. Start one with 'windscribe.sh --up' or 'windscribe.sh --up -p multi'."
	elif ((${#running[@]} > 1)); then
		printf 'Multiple Windscribe containers are running: %s\n' "${running[*]}" >&2
		printf "Specify a target service with -s/--service <service> (e.g. -s %s).\n" "${running[0]}" >&2
		exit 1
	fi

	RESOLVED_SVC=${running[0]}
}

# ── Subcommand implementations ────────────────────────────────────────────────
cmd_build() {
	local extra_args=()
	if [[ -n $BUILD_ARGS ]]; then
		read -r -a extra_args <<<"$BUILD_ARGS"
	fi
	docker build --network host \
		--build-arg DEBIAN_VERSION="$DEBIAN_VERSION" \
		--build-arg DOCKER_REGISTRY="$DOCKER_REGISTRY" \
		--build-arg APT_REGISTRY="$APT_REGISTRY" \
		--build-arg WINDSCRIBE_VERSION="$WINDSCRIBE_VERSION" \
		--build-arg WINDSCRIBE_ARCH="$WINDSCRIBE_ARCH" \
		"${extra_args[@]}" \
		-f "${DOCKER_DIR}/Dockerfile" \
		-t "$IMAGE" \
		"$DOCKER_DIR"
}

cmd_build_no_cache() {
	BUILD_ARGS="${BUILD_ARGS:+${BUILD_ARGS} }--no-cache"
	cmd_build
}

cmd_clean() {
	docker image rm "$IMAGE"
}

cmd_up() {
	mkdir -p "${PROJECT_DIR}/data"
	compose_up_flags up -d "${SERVICES[@]}"
}

cmd_stop() {
	compose_all stop "${SERVICES[@]}"
}

cmd_down() {
	compose_all down
}

cmd_restart() {
	compose_up_flags restart "${SERVICES[@]}"
}

cmd_logs() {
	compose_all logs -f "${SERVICES[@]}"
}

cmd_ps() {
	compose_all ps "${SERVICES[@]}"
}

cmd_config() {
	compose_all config
}

cmd_profiles() {
	"${COMPOSE_CMD[@]}" config --profiles 2>/dev/null ||
		awk '/^[[:space:]]*profiles:/ {
			in_p=1
			sub(/^[[:space:]]*profiles:[[:space:]]*/, "")
			if ($0 ~ /^\[/) {
				gsub(/[][ "]/, "")
				n=split($0, a, ",")
				for (i=1; i<=n; i++) if (a[i] != "") print a[i]
				in_p=0
			}
			next
		}
		in_p && /^[[:space:]]*-[[:space:]]+/ {
			sub(/^[[:space:]]*-[[:space:]]+/, "")
			gsub(/[" ]/, "")
			if ($0 != "") print $0
			next
		}
		in_p { in_p=0 }' "$COMPOSE_FILE" | sort -u
}

cmd_login() {
	mkdir -p "${PROJECT_DIR}/data"
	local cid
	cid=$("${COMPOSE_CMD[@]}" --profile default ps -q "$AUTH_SERVICE" 2>/dev/null || true)
	if [[ -n $cid && $(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null || true) == "true" ]]; then
		"${COMPOSE_CMD[@]}" --profile default exec -it "$AUTH_SERVICE" /usr/local/bin/windscribe-login
	else
		"${COMPOSE_CMD[@]}" --profile default run --rm --no-deps -it "$AUTH_SERVICE" /usr/local/bin/windscribe-login --standalone
	fi

	local multi_running
	multi_running=$("${COMPOSE_CMD[@]}" --profile multi --profile all ps --status running --services 2>/dev/null |
		grep -vx "$AUTH_SERVICE" | grep -vx 'windscribe-gost-proxy' || true)
	if [[ -n $multi_running ]]; then
		printf 'Note: running multi-location container(s) detected (%s).\n' "$(printf '%s ' $multi_running)"
		printf "Run 'scripts/windscribe.sh --restart -p multi' (or '-s <service>') to pick up the updated auth seed.\n"
	fi
}

cmd_logout() {
	resolve_single_service
	local args=(logout)
	[[ -n $FIREWALL_ARG ]] && args+=("$FIREWALL_ARG")
	compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec "${args[@]}"
}

cmd_clear_data() {
	if [[ -n $("${COMPOSE_CMD[@]}" --profile default ps -q "$AUTH_SERVICE" 2>/dev/null || true) ]]; then
		"${COMPOSE_CMD[@]}" --profile default exec -T "$AUTH_SERVICE" /usr/local/bin/windscribe-exec logout >/dev/null 2>&1 || true
	fi
	"${COMPOSE_CMD[@]}" --profile default --profile multi --profile all down || true
	if [[ -d "${PROJECT_DIR}/data" ]]; then
		find "${PROJECT_DIR}/data" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null ||
			docker run --rm -v "${PROJECT_DIR}/data:/data" --entrypoint /bin/sh "$IMAGE" \
				-c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +' 2>/dev/null ||
			true
	fi
	printf "Windscribe data cleared. Run 'windscribe.sh --login' and 'windscribe.sh --up' (or '--up -p multi') to sign in again.\n"
}

cmd_servers() {
	resolve_any_service
	local pro_mode
	pro_mode=$(printf '%s' "$PRO" | tr '[:upper:]' '[:lower:]')
	case "$pro_mode" in
	"" | all) pro_mode="all" ;;
	yes | true | 1 | on | only) pro_mode="only" ;;
	no | false | 0 | off | free | none) pro_mode="no" ;;
	*) die "Invalid --pro '${PRO}' (expected true|false|all)" ;;
	esac

	local args=(locations)
	[[ -n $TYPE ]] && args+=("$TYPE")

	local out
	out=$(compose_all exec -T "$RESOLVED_SVC" /usr/local/bin/windscribe-exec "${args[@]}") || exit $?
	if [[ $pro_mode == "only" ]]; then
		out=$(printf '%s\n' "$out" | grep -F '(Pro)' || true)
	elif [[ $pro_mode == "no" ]]; then
		out=$(printf '%s\n' "$out" | grep -Fv '(Pro)' || true)
	fi
	if [[ -n $FILTER ]]; then
		out=$(printf '%s\n' "$out" | grep -i -- "$FILTER" || true)
	fi
	[[ -n $out ]] && printf '%s\n' "$out" || true
}

cmd_servers_ping() {
	resolve_any_service
	local avail_norm
	avail_norm=$(printf '%s' "$AVAILABLE" | tr '[:upper:]' '[:lower:]')
	local py_args=(
		"${PROJECT_DIR}/scripts/windscribe-servers-ping.py"
		--conf "${PROJECT_DIR}/data/.config/Windscribe/Windscribe2.conf"
	)

	local PROFILE_FLAGS=()
	build_profile_flags all
	local compose_str="${COMPOSE_CMD[*]} ${PROFILE_FLAGS[*]}"
	py_args+=(--compose-cmd "$compose_str" --service "$RESOLVED_SVC")

	[[ -n $TYPE ]] && py_args+=(--type "$TYPE")
	[[ -n $PRO ]] && py_args+=(--pro "$PRO")
	[[ -n $FILTER ]] && py_args+=(--filter "$FILTER")
	case "$avail_norm" in
	"" | false | 0 | no | off) ;;
	true | 1 | yes | on) py_args+=(--available) ;;
	*) die "Invalid --available '${AVAILABLE}' (expected true|false)" ;;
	esac
	py_args+=(--sort "$SORT" --count "$COUNT" --timeout "$TIMEOUT" --workers "$WORKERS")

	python3 "${py_args[@]}"
}

cmd_status() {
	resolve_target_services
	local count=${#TARGET_SERVICES[@]}
	local rc=0 svc
	for svc in "${TARGET_SERVICES[@]}"; do
		if ((count > 1)); then
			printf '=== %s ===\n' "$svc"
		fi
		compose_all exec "${EXEC_TTY[@]}" "$svc" /usr/local/bin/windscribe-exec status || rc=1
	done
	exit "$rc"
}

cmd_connect() {
	resolve_single_service
	local connect_proto
	if ((PROTO_SET)); then
		connect_proto=$(trim "$PROTO")
	else
		connect_proto=$(trim "$WINDSCRIBE_PROTOCOL")
	fi

	local args=(connect)
	if [[ -n $STATIC ]]; then
		args+=(static "$STATIC")
		[[ -n $connect_proto ]] && args+=("$connect_proto")
	elif [[ -n $LOC ]]; then
		args+=("$LOC")
		[[ -n $connect_proto ]] && args+=("$connect_proto")
	elif [[ -n $connect_proto ]]; then
		args+=("$connect_proto")
	fi

	compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec "${args[@]}"
}

cmd_disconnect() {
	resolve_single_service
	compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec disconnect
}

cmd_firewall() {
	resolve_single_service
	if [[ -z $STATE ]]; then
		printf 'Usage: windscribe.sh --firewall on|off [-s <service>]\n'
		compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec status | grep -i '^Firewall:' || true
	else
		compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec firewall "$STATE"
	fi
}

cmd_protocols() {
	resolve_any_service
	compose_all exec -T "$RESOLVED_SVC" sh -c '
		protos=$(/usr/local/bin/windscribe-exec ports --help 2>/dev/null | sed -n "s/^[[:space:]]*protocol[[:space:]]\+//p" | head -n 1 | tr "," " ")
		[ -n "$protos" ] || protos="wireguard udp tcp stealth wstunnel"
		header=0
		for p in $protos; do
			ports=$(/usr/local/bin/windscribe-exec ports "$p" 2>&1) || { printf "%s\n" "$ports" >&2; exit 1; }
			if [ "$header" -eq 0 ]; then
				printf "%-10s  %s\n" "PROTOCOL" "PORTS"
				printf "%-10s  %s\n" "----------" "------------------------------------------------------------"
				header=1
			fi
			printf "%-10s  %s\n" "$p" "$ports"
		done
	'
}

cmd_ports() {
	resolve_any_service
	local proto=${PROTO:-wireguard}
	compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec ports "$proto"
}

cmd_ip() {
	resolve_target_services
	local count=${#TARGET_SERVICES[@]}
	local rc=0 svc out
	for svc in "${TARGET_SERVICES[@]}"; do
		if out=$(compose_all exec -T "$svc" curl -fsS --max-time 10 https://api.ipify.org 2>&1); then
			if ((count > 1)); then
				printf '%s: %s\n' "$svc" "$out"
			else
				printf '%s\n' "$out"
			fi
		else
			if ((count > 1)); then
				printf '%s: ERROR (%s)\n' "$svc" "$out" >&2
			else
				printf '%s\n' "$out" >&2
			fi
			rc=1
		fi
	done
	exit "$rc"
}

cmd_ip_rotate() {
	resolve_single_service
	compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec ip rotate
}

cmd_ip_fav() {
	resolve_single_service
	compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec ip fav
}

cmd_ip_unfav() {
	[[ -n $IP_ADDR ]] || die "Usage: windscribe.sh --ip-unfav <1.2.3.4> [-s <service>]"
	resolve_single_service
	compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec ip unfav "$IP_ADDR"
}

cmd_amneziawg() {
	resolve_any_service
	compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec amneziawg
}

cmd_keylimit() {
	[[ -n $MODE ]] || die "Usage: windscribe.sh --keylimit keep|delete [-s <service>]"
	resolve_single_service
	compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec keylimit "$MODE"
}

cmd_test_proxy() {
	resolve_target_services
	local rc=0 svc cid mode cport hport proxy_url ip_out
	for svc in "${TARGET_SERVICES[@]}"; do
		cid=$(compose_all ps -q "$svc" 2>/dev/null || true)
		mode=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" 2>/dev/null | awk -F= '$1=="WINDSCRIBE_PROXY_MODE"{print $2; exit}')
		cport=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" 2>/dev/null | awk -F= '$1=="WINDSCRIBE_PROXY_PORT"{print $2; exit}')
		mode=${mode:-$WINDSCRIBE_PROXY_MODE}
		cport=${cport:-$WINDSCRIBE_PROXY_PORT}
		mode=$(printf '%s' "$mode" | tr '[:lower:]' '[:upper:]')

		hport=$(compose_all port "$svc" "$cport" 2>/dev/null | awk -F: 'NR==1 {print $NF}')
		hport=${hport:-$cport}

		if [[ $mode == "HTTP" ]]; then
			proxy_url="http://${HOST}:${hport}"
		else
			proxy_url="socks5h://${HOST}:${hport}"
		fi

		printf '[%s] Testing %s... ' "$svc" "$proxy_url"
		if ip_out=$(curl -fsS --max-time 10 --proxy "$proxy_url" https://api.ipify.org 2>&1); then
			printf '%s\n' "$ip_out"
		else
			printf 'FAILED (%s)\n' "$ip_out" >&2
			rc=1
		fi
	done
	exit "$rc"
}

cmd_test_gost() {
	printf 'Testing GOST HTTP proxy http://%s:%s...\n' "$HOST" "$GOST_PROXY_PORT"
	curl -fsS --max-time 10 --proxy "http://${HOST}:${GOST_PROXY_PORT}" https://api.ipify.org
	printf '\n'
	printf 'Testing GOST SOCKS5 proxy socks5h://%s:%s...\n' "$HOST" "$GOST_PROXY_PORT"
	curl -fsS --max-time 10 --proxy "socks5h://${HOST}:${GOST_PROXY_PORT}" https://api.ipify.org
	printf '\n'
}

cmd_cli() {
	resolve_single_service
	if ((${#CLI_ARGS[@]} > 0)); then
		compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec "${CLI_ARGS[@]}"
	elif [[ -n $CMD_STR ]]; then
		local parts=()
		read -r -a parts <<<"$CMD_STR"
		compose_all exec "${EXEC_TTY[@]}" "$RESOLVED_SVC" /usr/local/bin/windscribe-exec "${parts[@]}"
	else
		die 'Usage: windscribe.sh --cli <subcommand...> [-s <service>]'
	fi
}

cmd_shell() {
	resolve_single_service
	compose_all exec -it "$RESOLVED_SVC" gosu "$SHELL_USER" /bin/bash
}

cmd_help() {
	cat <<EOF
Usage: scripts/windscribe.sh --<command> [options]

Selectors:
  -p, --profile <profiles>    Comma- or space-separated profiles (default: ${DEFAULT_PROFILE}; e.g. -p multi, -p "ch de")
  -s, --service <service>     Target a specific service (e.g. -s windscribe-ch, -s windscribe)

Build & lifecycle commands:
  --build [--args "..."]      Build ${IMAGE} (DEBIAN_VERSION=${DEBIAN_VERSION}, WINDSCRIBE_VERSION=${WINDSCRIBE_VERSION})
  --build-no-cache            Rebuild ignoring Docker cache
  --clean                     Remove ${IMAGE}
  --up                        Start profile(s) / service(s) in background
  --stop                      Stop profile(s) / service(s)
  --down                      Stop and remove containers for selected/all profiles
  --restart                   Restart profile(s) / service(s)
  --logs                      Follow container logs
  --ps                        List containers
  --config                    Validate and print resolved Compose config
  --profiles                  List available Compose profiles

Auth & data commands (shared across all profiles via ./data):
  --login                     Interactive login into shared ./data (supports CAPTCHA & 2FA)
  --logout [--firewall on]    Disconnect and log out
  --clear-data                Log out, stop all profiles, and wipe ./data

VPN & proxy commands:
  --servers                   List locations (--type fav|static, --pro true|false, --filter <pattern>)
  --servers-ping              Live host-side ping (--type, --pro, --filter, --available, --sort ping|name, --count, --timeout, --workers)
  --status                    Show Windscribe status (all running containers unless -s is set)
  --connect [LOC]             Connect (--loc <name>, --proto <proto[:port]>, --static <city>)
  --disconnect                Disconnect VPN
  --firewall [on|off]         Show or toggle firewall (--state on|off)
  --protocols                 List all supported VPN protocols and their available ports
  --ports [PROTO]             List ports for a protocol (default: wireguard; or --proto <name>)
  --ip                        Show external IP (all running containers unless -s is set)
  --ip-rotate                 Rotate VPN IP (Pro)
  --ip-fav                    Pin current VPN IP (Pro)
  --ip-unfav <IP>             Unpin VPN IP (Pro)
  --amneziawg                 List AmneziaWG censorship presets
  --keylimit <keep|delete>    Set WireGuard key limit policy (--mode keep|delete)
  --test-proxy [--host IP]    Test exposed built-in proxy (all running containers unless -s is set; default host: 127.0.0.1)
  --test-gost [--host IP]     Test GOST auto:// proxy (port ${GOST_PROXY_PORT} HTTP/SOCKS5)
  --cli <args...>             Run arbitrary windscribe-cli subcommand (or --cmd "...")
  --shell [--user USER]       Open shell in container (default user: windscribe)
  -h, --help                  Show this help

Examples:
  scripts/windscribe.sh --up -p multi
  scripts/windscribe.sh --test-proxy
  scripts/windscribe.sh --protocols
  scripts/windscribe.sh --status -s windscribe-ch
  scripts/windscribe.sh --connect --loc "New York" --proto wireguard:443 -s windscribe-us
EOF
}

# ── Argument parsing ──────────────────────────────────────────────────────────
if (($# == 0)); then
	cmd_help
	exit 0
fi

while (($# > 0)); do
	case "$1" in
	# Action flags
	--build) set_action build ;;
	--build-no-cache) set_action build-no-cache ;;
	--clean) set_action clean ;;
	--up) set_action up ;;
	--stop) set_action stop ;;
	--down) set_action down ;;
	--restart) set_action restart ;;
	--logs) set_action logs ;;
	--ps) set_action ps ;;
	--config) set_action config ;;
	--profiles) set_action profiles ;;
	--login) set_action login ;;
	--logout) set_action logout ;;
	--clear-data) set_action clear-data ;;
	--servers) set_action servers ;;
	--servers-ping) set_action servers-ping ;;
	--status) set_action status ;;
	--connect)
		set_action connect
		if [[ $# -ge 2 && -n $2 && $2 != -* && -z $LOC ]]; then
			LOC=$2
			shift
		fi
		;;
	--disconnect) set_action disconnect ;;
	--firewall)
		if [[ $ACTION == "logout" ]]; then
			[[ $# -ge 2 ]] || die "--firewall requires a value (e.g. on|off)"
			FIREWALL_ARG=$2
			shift
		else
			set_action firewall
			if [[ $# -ge 2 && $2 != -* ]]; then
				STATE=$2
				shift
			fi
		fi
		;;
	--protocols) set_action protocols ;;
	--ports)
		set_action ports
		if [[ $# -ge 2 && $2 != -* ]]; then
			PROTO=$2
			PROTO_SET=1
			shift
		fi
		;;
	--ip) set_action ip ;;
	--ip-rotate) set_action ip-rotate ;;
	--ip-fav) set_action ip-fav ;;
	--ip-unfav)
		set_action ip-unfav
		if [[ $# -ge 2 && $2 != -* ]]; then
			IP_ADDR=$2
			shift
		fi
		;;
	--amneziawg) set_action amneziawg ;;
	--keylimit)
		set_action keylimit
		if [[ $# -ge 2 && $2 != -* ]]; then
			MODE=$2
			shift
		fi
		;;
	--test-proxy) set_action test-proxy ;;
	--test-gost) set_action test-gost ;;
	--cli)
		set_action cli
		shift
		while (($# > 0)); do
			case "$1" in
			-p | --profile)
				[[ $# -ge 2 ]] || die "$1 requires a value"
				add_profiles "$2"
				shift 2
				;;
			-s | --service)
				[[ $# -ge 2 ]] || die "$1 requires a value"
				add_services "$2"
				shift 2
				;;
			--cmd)
				[[ $# -ge 2 ]] || die "$1 requires a value"
				CMD_STR=$2
				shift 2
				;;
			--)
				shift
				CLI_ARGS+=("$@")
				set --
				break
				;;
			*)
				CLI_ARGS+=("$1")
				shift
				;;
			esac
		done
		break
		;;
	--shell) set_action shell ;;
	-h | --help)
		cmd_help
		exit 0
		;;

	# Option flags
	-p | --profile)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		add_profiles "$2"
		shift
		;;
	-s | --service)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		add_services "$2"
		shift
		;;
	--args)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		BUILD_ARGS=$2
		shift
		;;
	--no-cache)
		BUILD_ARGS="${BUILD_ARGS:+${BUILD_ARGS} }--no-cache"
		;;
	--loc)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		LOC=$2
		shift
		;;
	--proto)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		PROTO=$2
		PROTO_SET=1
		shift
		;;
	--static)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		STATIC=$2
		shift
		;;
	--type)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		TYPE=$2
		shift
		;;
	--filter)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		FILTER=$2
		shift
		;;
	--pro)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		PRO=$2
		shift
		;;
	--available)
		if [[ $# -ge 2 && $2 != -* ]]; then
			AVAILABLE=$2
			shift
		else
			AVAILABLE="true"
		fi
		;;
	--sort)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		SORT=$2
		shift
		;;
	--count)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		COUNT=$2
		shift
		;;
	--timeout)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		TIMEOUT=$2
		shift
		;;
	--workers)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		WORKERS=$2
		shift
		;;
	--state)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		STATE=$2
		shift
		;;
	--mode)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		MODE=$2
		shift
		;;
	--ip-addr)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		IP_ADDR=$2
		shift
		;;
	--host)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		HOST=$2
		shift
		;;
	--cmd)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		CMD_STR=$2
		shift
		;;
	--user)
		[[ $# -ge 2 ]] || die "$1 requires a value"
		SHELL_USER=$2
		shift
		;;
	*)
		die "Unknown option '$1'. Run 'scripts/windscribe.sh --help' for usage."
		;;
	esac
	shift
done

[[ -n $ACTION ]] || die "No command specified. Run 'scripts/windscribe.sh --help' for usage."

case "$ACTION" in
build) cmd_build ;;
build-no-cache) cmd_build_no_cache ;;
clean) cmd_clean ;;
up) cmd_up ;;
stop) cmd_stop ;;
down) cmd_down ;;
restart) cmd_restart ;;
logs) cmd_logs ;;
ps) cmd_ps ;;
config) cmd_config ;;
profiles) cmd_profiles ;;
login) cmd_login ;;
logout) cmd_logout ;;
clear-data) cmd_clear_data ;;
servers) cmd_servers ;;
servers-ping) cmd_servers_ping ;;
status) cmd_status ;;
connect) cmd_connect ;;
disconnect) cmd_disconnect ;;
firewall) cmd_firewall ;;
protocols) cmd_protocols ;;
ports) cmd_ports ;;
ip) cmd_ip ;;
ip-rotate) cmd_ip_rotate ;;
ip-fav) cmd_ip_fav ;;
ip-unfav) cmd_ip_unfav ;;
amneziawg) cmd_amneziawg ;;
keylimit) cmd_keylimit ;;
test-proxy) cmd_test_proxy ;;
test-gost) cmd_test_gost ;;
cli) cmd_cli ;;
shell) cmd_shell ;;
*) die "Unsupported action '${ACTION}'" ;;
esac
