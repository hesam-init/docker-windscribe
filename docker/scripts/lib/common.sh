#!/usr/bin/env bash
# Shared constants and helpers for docker-windscribe runtime scripts.

WS_USER="windscribe"
WS_HOME="/data"
WS_CONF_DIR="${WS_HOME}/.config/Windscribe"
WS_CONF="${WS_CONF_DIR}/windscribe_cli.conf"

HELPER_PID=""
ENGINE_PID=""
STOPPING=0

log() {
	printf '%s [INFO] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

warn() {
	printf '%s [WARN] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

err() {
	printf '%s [ERROR] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

ws_uid() {
	id -u "$WS_USER"
}

ws_gid() {
	id -g "$WS_USER"
}

ws_runtime_dir() {
	printf '/run/user/%s\n' "$(ws_uid)"
}

# Execute windscribe-cli as the non-root runtime user while preserving TTY/stdio.
run_ws_cli() {
	if [[ $(id -u) -eq $(ws_uid) ]]; then
		env HOME="$WS_HOME" XDG_RUNTIME_DIR="$(ws_runtime_dir)" \
			/usr/bin/windscribe-cli "$@"
	else
		env HOME="$WS_HOME" XDG_RUNTIME_DIR="$(ws_runtime_dir)" \
			gosu "$WS_USER" /usr/bin/windscribe-cli "$@"
	fi
}

# Extract a trimmed value from `windscribe-cli status` for a given label (e.g. "Login").
ws_status_field() {
	local label=$1
	local status_out
	status_out=$(run_ws_cli status 2>/dev/null) || return 1
	printf '%s\n' "$status_out" | awk -F: -v k="$label" '
		$1 == k {
			sub(/^[^:]*:[[:space:]]*/, "", $0)
			gsub(/[[:space:]]+$/, "", $0)
			print $0
			exit
		}
	'
}

# Wait for an already-running container's Windscribe engine IPC to become responsive.
wait_for_engine_ipc() {
	local timeout=${1:-20}
	local max_polls i

	if [[ ! $timeout =~ ^[0-9]+$ ]] || ((timeout < 1)); then
		timeout=20
	fi
	max_polls=$((timeout * 2))

	for ((i = 0; i < max_polls; i++)); do
		if run_ws_cli status >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.5
	done

	err "Timed out waiting for Windscribe engine IPC to become ready"
	return 1
}

# Wait for Windscribe's transient login state ("Logging in" / "Logging out")
# to settle, storing the resulting Login field value in the named variable.
wait_for_login_settled() {
	local -n _ws_login_out=$1
	local timeout=${2:-${WINDSCRIBE_LOGIN_WAIT_TIMEOUT:-30}}
	local max_polls i state logged_wait=0

	if [[ ! $timeout =~ ^[0-9]+$ ]] || ((timeout < 1)); then
		warn "Invalid WINDSCRIBE_LOGIN_WAIT_TIMEOUT='${timeout}'; defaulting to 30s"
		timeout=30
	fi
	max_polls=$((timeout * 2))

	state=$(ws_status_field "Login" || true)
	for ((i = 0; i < max_polls; i++)); do
		case "$state" in
		"Logging in" | "Logging out" | "")
			if ((!logged_wait)); then
				log "Windscribe login state is '${state:-unknown}'; waiting up to ${timeout}s for session to settle..."
				logged_wait=1
			fi
			if [[ -n ${ENGINE_PID:-} ]]; then
				if ! kill -0 "$ENGINE_PID" 2>/dev/null; then
					err "Windscribe engine (PID ${ENGINE_PID}) exited while waiting for login to settle"
					_ws_login_out=""
					return 1
				fi
			elif ! pgrep -f '^/opt/windscribe/Windscribe' >/dev/null 2>&1; then
				err "Windscribe engine is not running while waiting for login to settle"
				_ws_login_out=""
				return 1
			fi
			sleep 0.5
			state=$(ws_status_field "Login" || true)
			;;
		*)
			break
			;;
		esac
	done

	_ws_login_out=$state
	return 0
}

normalize_bool() {
	local val=${1,,}
	case "$val" in
	true | 1 | yes | on) printf 'true\n' ;;
	false | 0 | no | off) printf 'false\n' ;;
	*)
		err "Invalid boolean value '$1' (expected true|false)"
		return 1
		;;
	esac
}

# Idempotently upsert key=value inside [section] of an INI file, preserving all other keys.
ini_set_key() {
	local file=$1
	local section=$2
	local key=$3
	local value=$4
	local tmp="${file}.tmp.$$"

	mkdir -p "$(dirname "$file")"
	[[ -f $file ]] || : >"$file"

	awk -v sec="$section" -v k="$key" -v v="$value" '
		BEGIN {
			in_sec = 0
			sec_found = 0
			key_written = 0
		}
		/^[[:space:]]*\[.*\][[:space:]]*$/ {
			if (in_sec && !key_written) {
				print k "=" v
				key_written = 1
			}
			line_sec = $0
			sub(/^[[:space:]]*\[/, "", line_sec)
			sub(/\][[:space:]]*$/, "", line_sec)
			if (line_sec == sec) {
				in_sec = 1
				sec_found = 1
			} else {
				in_sec = 0
			}
			print $0
			next
		}
		{
			if (in_sec && $0 ~ "^[[:space:]]*" k "[[:space:]]*=") {
				if (!key_written) {
					print k "=" v
					key_written = 1
				}
				next
			}
			print $0
		}
		END {
			if (in_sec && !key_written) {
				print k "=" v
			} else if (!sec_found) {
				if (NR > 0) print ""
				print "[" sec "]"
				print k "=" v
			}
		}
	' "$file" >"$tmp" && mv "$tmp" "$file"
}

# Merge managed connection and proxy settings into windscribe_cli.conf.
sync_windscribe_conf() {
	local lan_bypass proxy_enabled proxy_mode proxy_port proxy_while_connected

	lan_bypass=$(normalize_bool "${WINDSCRIBE_LAN_BYPASS:-true}")
	proxy_enabled=$(normalize_bool "${WINDSCRIBE_PROXY_ENABLED:-true}")
	proxy_while_connected=$(normalize_bool "${WINDSCRIBE_PROXY_WHILE_CONNECTED:-true}")

	proxy_mode=${WINDSCRIBE_PROXY_MODE:-SOCKS}
	proxy_mode=${proxy_mode^^}
	case "$proxy_mode" in
	SOCKS | HTTP) ;;
	*)
		err "Invalid WINDSCRIBE_PROXY_MODE='$proxy_mode' (expected SOCKS or HTTP)"
		return 1
		;;
	esac

	proxy_port=${WINDSCRIBE_PROXY_PORT:-1080}
	if [[ ! $proxy_port =~ ^[0-9]+$ ]] || ((proxy_port < 1024 || proxy_port > 65535)); then
		err "Invalid WINDSCRIBE_PROXY_PORT='$proxy_port' (expected integer 1024-65535)"
		return 1
	fi

	ini_set_key "$WS_CONF" "Connection" "AllowLANTraffic" "$lan_bypass"
	ini_set_key "$WS_CONF" "Connection" "Autoconnect" "false"
	ini_set_key "$WS_CONF" "Connection" "ShareProxyGatewayEnabled" "$proxy_enabled"
	ini_set_key "$WS_CONF" "Connection" "ShareProxyGatewayMode" "$proxy_mode"
	ini_set_key "$WS_CONF" "Connection" "ShareProxyGatewayPort" "$proxy_port"
	ini_set_key "$WS_CONF" "Connection" "ShareProxyGatewayWhileConnected" "$proxy_while_connected"

	chown -R "$(ws_uid):$(ws_gid)" "$WS_CONF_DIR"
	log "Synced windscribe_cli.conf (LAN bypass=${lan_bypass}, Proxy=${proxy_enabled} ${proxy_mode}:${proxy_port})"
}

# Add explicit main-table routes for LAN/RFC1918 subnets via the container's default
# Docker bridge gateway so return traffic for LAN proxy clients does not fall through
# into the VPN tunnel (WireGuard table 51820 / OpenVPN /1 routes).
setup_lan_routes() {
	local lan_bypass subnets gw dev raw_cidr cidr
	local -a subnet_list configured=()

	lan_bypass=$(normalize_bool "${WINDSCRIBE_LAN_BYPASS:-true}") || lan_bypass="true"
	if [[ $lan_bypass != "true" ]]; then
		log "WINDSCRIBE_LAN_BYPASS=false; skipping LAN bypass routes"
		return 0
	fi

	subnets=${WINDSCRIBE_LAN_SUBNETS:-10.0.0.0/8,172.16.0.0/12,192.168.0.0/16}
	if [[ ${subnets,,} == "none" ]]; then
		log "WINDSCRIBE_LAN_SUBNETS=none; skipping LAN bypass routes"
		return 0
	fi

	read -r gw dev < <(
		ip -4 route show default 2>/dev/null | awk '
			{
				g = ""; d = ""
				for (i = 1; i <= NF; i++) {
					if ($i == "via" && i < NF) g = $(i + 1)
					if ($i == "dev" && i < NF) d = $(i + 1)
				}
				if (g != "" && d != "") {
					print g, d
					exit
				}
			}
		'
	)
	if [[ -z ${gw:-} || -z ${dev:-} ]]; then
		warn "Could not determine default IPv4 gateway/interface; skipping LAN bypass routes"
		return 0
	fi

	IFS=',' read -r -a subnet_list <<<"$subnets"
	for raw_cidr in "${subnet_list[@]}"; do
		cidr=${raw_cidr//[[:space:]]/}
		[[ -n $cidr ]] || continue

		if [[ ! $cidr =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([1-9]|[12][0-9]|3[0-2])$ ]]; then
			warn "Ignoring invalid WINDSCRIBE_LAN_SUBNETS entry '${cidr}'"
			continue
		fi

		if [[ -n $(ip -4 route show exact "$cidr" scope link 2>/dev/null) ]]; then
			log "Skipping LAN route ${cidr} (already directly connected via kernel link route)"
			continue
		fi

		if ip -4 route replace "$cidr" via "$gw" dev "$dev"; then
			configured+=("$cidr")
		else
			warn "Failed to add LAN route ${cidr} via ${gw} dev ${dev}"
		fi
	done

	if ((${#configured[@]} > 0)); then
		log "Configured LAN bypass routes via ${gw} (${dev}): ${configured[*]}"
	fi
}

# Protect GOST independently of the Windscribe app's firewall setting.
setup_gost_kill_switch() {
	local port=${GOST_PROXY_PORT:-}
	[[ -n $port ]] || return 0

	if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || ((port > 65535)); then
		err "Invalid GOST_PROXY_PORT='$port' (expected integer 1-65535)"
		return 1
	fi
	if [[ $(ws_uid) == 65532 ]]; then
		err "UID 65532 is reserved for the GOST kill switch; choose a different PUID"
		return 1
	fi

	# Allow client replies and VPN traffic. OpenVPN's kernel offload can
	# retain GOST's UID on encapsulated packets carrying OpenVPN's socket mark.
	# Check before Docker's DNS DNAT so GOST cannot use the embedded resolver.
	nft -f - <<EOF
destroy table inet gost_kill_switch
table inet gost_kill_switch {
    chain output {
        type filter hook output priority -110; policy accept;
        meta skuid 65532 tcp sport $port ct direction reply return
        meta skuid 65532 oifname "tun*" return
        meta skuid 65532 oifname "utun420" return
        meta skuid 65532 meta mark 0x4f56 return
        meta skuid 65532 counter reject
    }
}
EOF
	# Signal readiness in this network namespace, including after a Docker restart.
	ip -4 addr replace 127.127.0.1/32 dev lo
	log "Installed GOST kill switch (port $port)"
}

apply_vpn_preferences() {
	local fw=${WINDSCRIBE_FIREWALL:-}
	[[ -n $fw ]] || return 0
	fw=${fw,,}
	case "$fw" in
	on | off)
		log "Setting Windscribe firewall: $fw"
		if ! run_ws_cli firewall "$fw"; then
			warn "Failed to set firewall to '$fw'"
		fi
		;;
	*)
		warn "Ignoring unknown WINDSCRIBE_FIREWALL='$fw' (expected on or off)"
		;;
	esac
}

auto_connect_if_configured() {
	local auto_connect loc proto
	auto_connect=$(normalize_bool "${WINDSCRIBE_AUTO_CONNECT:-true}") || return 0
	loc=${WINDSCRIBE_LOCATION:-}
	proto=${WINDSCRIBE_PROTOCOL:-}

	if [[ $auto_connect != "true" || -z $loc ]]; then
		return 0
	fi

	log "Connecting to Windscribe location='${loc}'${proto:+ protocol='${proto}'}..."
	if [[ -n $proto ]]; then
		run_ws_cli connect "$loc" "$proto" || warn "Auto-connect failed (you can retry with 'make connect')."
	else
		run_ws_cli connect "$loc" || warn "Auto-connect failed (you can retry with 'make connect')."
	fi
}

ensure_tun_device() {
	if [[ ! -c /dev/net/tun ]]; then
		log "Creating /dev/net/tun device node..."
		mkdir -p /dev/net
		mknod /dev/net/tun c 10 200
		chmod 0666 /dev/net/tun
	fi
}

setup_runtime_user() {
	local puid=${PUID:-1000}
	local pgid=${PGID:-1000}
	local cur_uid cur_gid

	if [[ ! $puid =~ ^[0-9]+$ || ! $pgid =~ ^[0-9]+$ ]]; then
		err "PUID and PGID must be numeric (got PUID='${puid}', PGID='${pgid}')"
		exit 1
	fi
	if ((puid == 0 || pgid == 0)); then
		err "PUID and PGID must be non-zero (windscribe-cli cannot run as root)"
		exit 1
	fi

	cur_uid=$(id -u "$WS_USER")
	cur_gid=$(id -g "$WS_USER")

	if ((cur_gid != pgid)); then
		groupmod -o -g "$pgid" "$WS_USER"
		chgrp "$WS_USER" /opt/windscribe/Windscribe
		chmod 2755 /opt/windscribe/Windscribe
	fi
	if ((cur_uid != puid)); then
		usermod -o -u "$puid" "$WS_USER"
	fi

	local rdir
	rdir=$(ws_runtime_dir)
	mkdir -p \
		"$WS_HOME" \
		"$WS_CONF_DIR" \
		"${WS_HOME}/.local/share/Windscribe" \
		"${WS_HOME}/.cache/Windscribe" \
		"$rdir"
	chown -R "${puid}:${pgid}" "$WS_HOME" "$rdir"
	chmod 0700 "$rdir"
}

# Copy shared authentication state from a read-only seed directory (e.g. /auth)
# into this container's isolated /data directory so multiple containers can share
# one login without concurrent writes to the same host directory.
seed_auth_data() {
	local seed_dir=${WINDSCRIBE_AUTH_SEED_DIR:-}
	[[ -n $seed_dir ]] || return 0

	if [[ ! -d $seed_dir ]]; then
		warn "WINDSCRIBE_AUTH_SEED_DIR='${seed_dir}' does not exist; skipping auth seed"
		return 0
	fi

	local seed_mid_file="${seed_dir}/.machine-id"
	local local_mid_file="${WS_HOME}/.machine-id"
	local seed_ws2="${seed_dir}/.config/Windscribe/Windscribe2.conf"
	local local_ws2="${WS_CONF_DIR}/Windscribe2.conf"
	local seed_cli="${seed_dir}/.config/Windscribe/windscribe_cli.conf"
	local local_cli="${WS_CONF}"

	# Propagate base CLI preferences (DNS, AmneziaWG, etc.) before sync_windscribe_conf
	# applies this container's environment overrides.
	if [[ -f $seed_cli ]]; then
		mkdir -p "$WS_CONF_DIR"
		cp -f "$seed_cli" "$local_cli"
	fi

	if [[ ! -s $seed_ws2 ]]; then
		warn "No authenticated Windscribe session found in ${seed_dir}. Run 'make login' first, then restart this container."
		chown -R "$(ws_uid):$(ws_gid)" "$WS_HOME"
		return 0
	fi

	local seed_auth="" local_auth="" seed_mid="" local_mid=""
	seed_auth=$(awk -F= '$1 == "authHash" { sub(/^[^=]*=/, ""); gsub(/[[:space:]]+$/, ""); print; exit }' "$seed_ws2" 2>/dev/null || true)
	if [[ -z $seed_auth ]]; then
		warn "Auth seed ${seed_ws2} is not logged in (no authHash). Run 'make login' first, then restart this container."
		chown -R "$(ws_uid):$(ws_gid)" "$WS_HOME"
		return 0
	fi

	if [[ -s $local_ws2 ]]; then
		local_auth=$(awk -F= '$1 == "authHash" { sub(/^[^=]*=/, ""); gsub(/[[:space:]]+$/, ""); print; exit }' "$local_ws2" 2>/dev/null || true)
	fi
	if [[ -s $seed_mid_file ]]; then
		seed_mid=$(tr -d '[:space:]' <"$seed_mid_file")
	fi
	if [[ -s $local_mid_file ]]; then
		local_mid=$(tr -d '[:space:]' <"$local_mid_file")
	fi

	if [[ ! -s $local_ws2 || $seed_auth != "$local_auth" || ( -n $seed_mid && $seed_mid != "$local_mid" ) ]]; then
		mkdir -p "$WS_CONF_DIR"
		if [[ -s $seed_mid_file ]]; then
			cp -f "$seed_mid_file" "$local_mid_file"
		fi
		cp -f "$seed_ws2" "$local_ws2"
		log "Seeded Windscribe auth state from ${seed_dir} into ${WS_HOME}"
	else
		log "Auth seed in ${seed_dir} matches ${WS_HOME}; keeping existing container runtime state"
	fi

	# Keep Windscribe2.conf's cached proxy port aligned with this container's configured port.
	local proxy_port=${WINDSCRIBE_PROXY_PORT:-1080}
	if [[ -f $local_ws2 && $proxy_port =~ ^[0-9]+$ ]] && ((proxy_port >= 1024 && proxy_port <= 65535)); then
		if grep -q '^httpSocksProxyPort=' "$local_ws2" 2>/dev/null; then
			ini_set_key "$local_ws2" "General" "httpSocksProxyPort" "$proxy_port"
		fi
	fi

	chown -R "$(ws_uid):$(ws_gid)" "$WS_HOME"
}

ensure_machine_id() {
	local mid_file="${WS_HOME}/.machine-id"
	local machine_id=""

	if [[ -s $mid_file ]]; then
		machine_id=$(tr -d '[:space:]' <"$mid_file")
	fi

	if [[ ! $machine_id =~ ^[0-9a-fA-F]{32}$ ]]; then
		if command -v dbus-uuidgen >/dev/null 2>&1; then
			machine_id=$(dbus-uuidgen)
		else
			machine_id=$(tr -d '-' </proc/sys/kernel/random/uuid)
		fi
		printf '%s\n' "$machine_id" >"$mid_file"
		chown "$(ws_uid):$(ws_gid)" "$mid_file"
		chmod 0644 "$mid_file"
		log "Generated persistent machine-id in ${mid_file}"
	fi

	printf '%s\n' "$machine_id" >/etc/machine-id
	mkdir -p /var/lib/dbus
	printf '%s\n' "$machine_id" >/var/lib/dbus/machine-id
}

cleanup_stale_runtime() {
	local rdir
	rdir=$(ws_runtime_dir)
	rm -f /var/run/windscribe/helper.sock /var/run/windscribe/app.lock /var/run/windscribe/ovpn-mgmt.sock
	rm -f "${rdir}/windscribe.lock" "${rdir}/windscribe-localipc.sock"
}

start_helper() {
	log "Starting Windscribe helper daemon..."
	env PATH=/usr/sbin:/usr/bin:/sbin:/bin /opt/windscribe/helper &
	HELPER_PID=$!

	local i
	for ((i = 0; i < 30; i++)); do
		if ! kill -0 "$HELPER_PID" 2>/dev/null; then
			err "Windscribe helper exited prematurely"
			return 1
		fi
		if [[ -S /var/run/windscribe/helper.sock ]]; then
			log "Windscribe helper ready (PID ${HELPER_PID})"
			return 0
		fi
		sleep 0.5
	done

	err "Timed out waiting for /var/run/windscribe/helper.sock"
	return 1
}

start_engine() {
	local rdir
	rdir=$(ws_runtime_dir)

	log "Starting Windscribe headless engine as ${WS_USER} (UID=$(ws_uid))..."
	env HOME="$WS_HOME" XDG_RUNTIME_DIR="$rdir" \
		gosu "$WS_USER" /opt/windscribe/Windscribe &
	ENGINE_PID=$!

	local i
	for ((i = 0; i < 40; i++)); do
		if ! kill -0 "$ENGINE_PID" 2>/dev/null; then
			err "Windscribe engine exited prematurely"
			return 1
		fi
		if run_ws_cli status >/dev/null 2>&1; then
			log "Windscribe engine IPC ready (PID ${ENGINE_PID})"
			return 0
		fi
		sleep 0.5
	done

	err "Timed out waiting for Windscribe engine IPC"
	return 1
}

stop_daemons() {
	((STOPPING)) && return 0
	STOPPING=1

	if [[ ${1:-} == "--disconnect" ]]; then
		run_ws_cli disconnect >/dev/null 2>&1 || true
	fi

	local i
	# Stop engine first and wait for it to flush Windscribe2.conf / authHash to /data.
	if [[ -n $ENGINE_PID ]] && kill -0 "$ENGINE_PID" 2>/dev/null; then
		kill -TERM "$ENGINE_PID" 2>/dev/null || true
		for ((i = 0; i < 10; i++)); do
			kill -0 "$ENGINE_PID" 2>/dev/null || break
			sleep 0.5
		done
		kill -KILL "$ENGINE_PID" 2>/dev/null || true
		wait "$ENGINE_PID" 2>/dev/null || true
	fi

	if [[ -n $HELPER_PID ]] && kill -0 "$HELPER_PID" 2>/dev/null; then
		kill -TERM "$HELPER_PID" 2>/dev/null || true
		for ((i = 0; i < 6; i++)); do
			kill -0 "$HELPER_PID" 2>/dev/null || break
			sleep 0.5
		done
		kill -KILL "$HELPER_PID" 2>/dev/null || true
		wait "$HELPER_PID" 2>/dev/null || true
	fi
}
