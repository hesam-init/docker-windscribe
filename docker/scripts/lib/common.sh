#!/usr/bin/env bash
# Shared constants and helpers for docker-windscribe runtime scripts.

WS_USER="windscribe"
WS_HOME="/data"
WS_CONF_DIR="${WS_HOME}/.config/Windscribe"
WS_CONF="${WS_CONF_DIR}/windscribe_cli.conf"
WS_STATE_CONF="${WS_CONF_DIR}/Windscribe2.conf"

PROXY_UID=65532
PROXY_GID=65532
PROXY_CONF_DIR="/run/3proxy"
PROXY_CONF="${PROXY_CONF_DIR}/3proxy.cfg"

HELPER_PID=""
ENGINE_PID=""
PROXY_PID=""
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

# Execute a command as the non-root runtime user without forking a wrapper.
run_as_ws() {
	if [[ $(id -u) -eq $(ws_uid) ]]; then
		env HOME="$WS_HOME" XDG_RUNTIME_DIR="$(ws_runtime_dir)" "$@"
	else
		env HOME="$WS_HOME" XDG_RUNTIME_DIR="$(ws_runtime_dir)" \
			setpriv --reuid="$(ws_uid)" --regid="$(ws_gid)" --init-groups -- "$@"
	fi
}

# Execute windscribe-cli as the non-root runtime user while preserving TTY/stdio.
run_ws_cli() {
	run_as_ws /usr/bin/windscribe-cli "$@"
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

# Return 0 if Windscribe2.conf contains a non-empty persisted authHash.
has_saved_auth_session() {
	local auth_hash
	auth_hash=$(ini_get_key "$WS_STATE_CONF" "General" "authHash")
	auth_hash=$(trim_whitespace "$auth_hash")
	[[ -n $auth_hash && $auth_hash != '""' && $auth_hash != "@Invalid()" ]]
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

trim_whitespace() {
	local val=$1
	val=${val#"${val%%[![:space:]]*}"}
	val=${val%"${val##*[![:space:]]}"}
	printf '%s\n' "$val"
}

# Read key from [section] of an INI file (prints nothing if absent).
ini_get_key() {
	local file=$1
	local section=$2
	local key=$3
	[[ -f $file ]] || return 0

	awk -v sec="$section" -v k="$key" '
		/^[[:space:]]*\[.*\][[:space:]]*$/ {
			line_sec = $0
			sub(/^[[:space:]]*\[/, "", line_sec)
			sub(/\][[:space:]]*$/, "", line_sec)
			in_sec = (line_sec == sec)
			next
		}
		in_sec && $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
			val = $0
			sub(/^[^=]*=/, "", val)
			sub(/\r$/, "", val)
			print val
			exit
		}
	' "$file"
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

	INI_VAL="$value" awk -v sec="$section" -v k="$key" '
		BEGIN {
			v = ENVIRON["INI_VAL"]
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

is_valid_ipv4() {
	local addr=$1
	local o1 o2 o3 o4
	[[ $addr =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
	o1=${BASH_REMATCH[1]}
	o2=${BASH_REMATCH[2]}
	o3=${BASH_REMATCH[3]}
	o4=${BASH_REMATCH[4]}
	((10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255))
}

# Parse WINDSCRIBE_PROXY ([http|socks|socks5]://[user:pass@]host:port) into nameref outputs.
parse_upstream_proxy() {
	local raw
	local -n _out_mode=$2
	local -n _out_host=$3
	local -n _out_port=$4
	local -n _out_user=$5
	local -n _out_pass=$6

	raw=$(trim_whitespace "$1")
	if [[ -z $raw ]]; then
		err "WINDSCRIBE_PROXY is empty"
		return 1
	fi

	local scheme="http" rest="$raw" mode="" creds="" hostport="" user="" pass="" host="" port=""
	if [[ $rest == *"://"* ]]; then
		scheme=${rest%%://*}
		scheme=${scheme,,}
		rest=${rest#*://}
	fi

	case "$scheme" in
	http)
		mode="HTTP"
		;;
	socks | socks5 | socks5h | socks4 | socks4a)
		mode="SOCKS"
		;;
	*)
		err "Unsupported WINDSCRIBE_PROXY scheme '${scheme}' (expected http, socks, or socks5)"
		return 1
		;;
	esac

	# Strip optional trailing path (e.g. http://host.docker.internal:2080/)
	rest=${rest%%/*}
	if [[ -z $rest ]]; then
		err "Invalid WINDSCRIBE_PROXY (missing host:port)"
		return 1
	fi

	if [[ $rest == *"@"* ]]; then
		creds=${rest%@*}
		hostport=${rest##*@}
		if [[ $creds == *":"* ]]; then
			user=${creds%%:*}
			pass=${creds#*:}
		else
			user=$creds
			pass=""
		fi
	else
		hostport=$rest
	fi

	if [[ $hostport == *"["* || $hostport == *"]"* ]]; then
		err "IPv6 addresses are not supported in WINDSCRIBE_PROXY (Windscribe ProxyAddress requires IPv4)"
		return 1
	fi

	if [[ $hostport != *":"* ]]; then
		err "Invalid WINDSCRIBE_PROXY host/port '${hostport}' (expected host:port, e.g. http://host.docker.internal:2080)"
		return 1
	fi

	host=${hostport%%:*}
	port=${hostport#*:}

	if [[ -z $host || $host == *[[:space:]]* || $host == *":"* ]]; then
		err "Invalid WINDSCRIBE_PROXY host '${host}'"
		return 1
	fi

	if [[ ! $port =~ ^[0-9]+$ ]] || ((10#$port < 1 || 10#$port > 65535)); then
		err "Invalid WINDSCRIBE_PROXY port '${port}' (expected integer 1-65535)"
		return 1
	fi
	port=$((10#$port))

	_out_mode=$mode
	_out_host=$host
	_out_port=$port
	_out_user=$user
	_out_pass=$pass
}

# Resolve a proxy hostname/domain (including host.docker.internal) to an IPv4 address.
resolve_ipv4_host() {
	local host=$1
	local ip=""

	if is_valid_ipv4 "$host"; then
		printf '%s\n' "$host"
		return 0
	fi

	if command -v getent >/dev/null 2>&1; then
		ip=$(getent ahostsv4 "$host" 2>/dev/null | awk 'NR == 1 { print $1; exit }')
		if [[ -z $ip ]]; then
			ip=$(getent hosts "$host" 2>/dev/null | awk '$1 ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ { print $1; exit }')
		fi
	fi

	if [[ -z $ip ]] || ! is_valid_ipv4 "$ip"; then
		err "Failed to resolve WINDSCRIBE_PROXY host '${host}' to an IPv4 address (for host.docker.internal, ensure Docker extra_hosts host-gateway is configured)"
		return 1
	fi

	printf '%s\n' "$ip"
}

effective_tcp_port() {
	local raw_proto port
	raw_proto=$(trim_whitespace "${WINDSCRIBE_PROTOCOL:-}")
	if [[ ${raw_proto,,} =~ ^tcp:([0-9]+)$ ]]; then
		port=$((10#${BASH_REMATCH[1]}))
		if ((port >= 1 && port <= 65535)); then
			printf '%s\n' "$port"
			return 0
		fi
	fi
	printf '443\n'
}

effective_windscribe_protocol() {
	local raw_proxy raw_proto tcp_port
	raw_proxy=$(trim_whitespace "${WINDSCRIBE_PROXY:-}")
	raw_proto=$(trim_whitespace "${WINDSCRIBE_PROTOCOL:-}")

	if [[ -n $raw_proxy ]]; then
		tcp_port=$(effective_tcp_port)
		printf 'tcp:%s\n' "$tcp_port"
	else
		printf '%s\n' "$raw_proto"
	fi
}

# Merge managed connection settings into windscribe_cli.conf.
# Windscribe's built-in proxy gateway is disabled so 3proxy owns the proxy port.
# When WINDSCRIBE_FIREWALL is on/off, set FirewallMode=Manual so Auto mode does
# not override it on connect/disconnect (and Always On cannot block off).
# When WINDSCRIBE_PROXY is set, resolve hostnames to IPv4 and force TCP mode.
sync_windscribe_conf() {
	local lan_bypass fw fw_mode=""
	local raw_proxy prev_proxy_mode proxy_mode="" proxy_host="" proxy_port="" proxy_user="" proxy_pass="" proxy_ip="" tcp_port="" raw_proto=""

	lan_bypass=$(normalize_bool "${WINDSCRIBE_LAN_BYPASS:-true}")
	fw=${WINDSCRIBE_FIREWALL:-}
	fw=${fw,,}
	raw_proxy=$(trim_whitespace "${WINDSCRIBE_PROXY:-}")
	prev_proxy_mode=$(ini_get_key "$WS_CONF" "Connection" "ProxyMode")

	ini_set_key "$WS_CONF" "Connection" "AllowLANTraffic" "$lan_bypass"
	ini_set_key "$WS_CONF" "Connection" "Autoconnect" "false"
	ini_set_key "$WS_CONF" "Connection" "ShareProxyGatewayEnabled" "false"

	case "$fw" in
	on | off)
		fw_mode="Manual"
		ini_set_key "$WS_CONF" "Connection" "FirewallMode" "$fw_mode"
		;;
	esac

	if [[ -n $raw_proxy ]]; then
		parse_upstream_proxy "$raw_proxy" proxy_mode proxy_host proxy_port proxy_user proxy_pass
		proxy_ip=$(resolve_ipv4_host "$proxy_host")
		tcp_port=$(effective_tcp_port)

		raw_proto=$(trim_whitespace "${WINDSCRIBE_PROTOCOL:-}")
		if [[ -n $raw_proto && ! ${raw_proto,,} =~ ^tcp(:[0-9]+)?$ ]]; then
			log "WINDSCRIBE_PROXY is set; overriding WINDSCRIBE_PROTOCOL='${raw_proto}' to tcp:${tcp_port}"
		fi

		ini_set_key "$WS_CONF" "Connection" "ProxyMode" "$proxy_mode"
		ini_set_key "$WS_CONF" "Connection" "ProxyAddress" "$proxy_ip"
		ini_set_key "$WS_CONF" "Connection" "ProxyPort" "$proxy_port"
		ini_set_key "$WS_CONF" "Connection" "ProxyUsername" "$proxy_user"
		ini_set_key "$WS_CONF" "Connection" "ProxyPassword" "$proxy_pass"
		ini_set_key "$WS_CONF" "Connection" "ConnectionMode" "Manual"
		ini_set_key "$WS_CONF" "Connection" "ManualConnectionProtocol" "TCP"
		ini_set_key "$WS_CONF" "Connection" "ManualConnectionPort" "$tcp_port"

		if [[ $proxy_host == "$proxy_ip" ]]; then
			log "Configured Windscribe upstream proxy (${proxy_mode} ${proxy_ip}:${proxy_port}${proxy_user:+, auth user=${proxy_user}}); switched protocol mode to TCP:${tcp_port}"
		else
			log "Configured Windscribe upstream proxy (${proxy_mode} ${proxy_host} -> ${proxy_ip}:${proxy_port}${proxy_user:+, auth user=${proxy_user}}); switched protocol mode to TCP:${tcp_port}"
		fi
	else
		ini_set_key "$WS_CONF" "Connection" "ProxyMode" "None"
		ini_set_key "$WS_CONF" "Connection" "ProxyAddress" ""
		ini_set_key "$WS_CONF" "Connection" "ProxyPort" "0"
		ini_set_key "$WS_CONF" "Connection" "ProxyUsername" ""
		ini_set_key "$WS_CONF" "Connection" "ProxyPassword" ""

		if [[ -n ${prev_proxy_mode:-} && ${prev_proxy_mode,,} != "none" ]]; then
			ini_set_key "$WS_CONF" "Connection" "ConnectionMode" "Auto"
			log "WINDSCRIBE_PROXY is unset; disabled upstream proxy (ProxyMode=None) and restored ConnectionMode=Auto"
		fi
	fi

	chmod 0600 "$WS_CONF"
	chown -R "$(ws_uid):$(ws_gid)" "$WS_CONF_DIR"
	log "Synced windscribe_cli.conf (LAN bypass=${lan_bypass}, built-in proxy=false${fw_mode:+, firewall mode=${fw_mode}}, upstream proxy=${proxy_mode:-None})"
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

proxy_is_enabled() {
	local enabled
	enabled=$(normalize_bool "${PROXY_ENABLED:-true}") || return 1
	[[ $enabled == "true" ]]
}

# Protect 3proxy independently of the Windscribe app's firewall setting.
setup_proxy_kill_switch() {
	if ! proxy_is_enabled; then
		nft destroy table inet proxy_kill_switch >/dev/null 2>&1 || true
		log "PROXY_ENABLED=false; skipping 3proxy kill switch"
		return 0
	fi

	local port=${PROXY_PORT:-1080}
	if [[ ! $port =~ ^[0-9]+$ ]] || ((port < 1024 || port > 65535)); then
		err "Invalid PROXY_PORT='$port' (expected integer 1024-65535)"
		return 1
	fi
	if [[ $(ws_uid) == "$PROXY_UID" ]]; then
		err "UID ${PROXY_UID} is reserved for the 3proxy kill switch; choose a different PUID"
		return 1
	fi

	# Allow client replies and VPN traffic. OpenVPN's kernel offload can
	# retain 3proxy's UID on encapsulated packets carrying OpenVPN's socket mark.
	# Check before Docker's DNS DNAT so 3proxy cannot use the embedded resolver.
	nft -f - <<EOF
destroy table inet proxy_kill_switch
table inet proxy_kill_switch {
    chain output {
        type filter hook output priority -110; policy accept;
        meta skuid ${PROXY_UID} tcp sport ${port} ct direction reply return
        meta skuid ${PROXY_UID} oifname "tun*" return
        meta skuid ${PROXY_UID} oifname "utun420" return
        meta skuid ${PROXY_UID} meta mark 0x4f56 return
        meta skuid ${PROXY_UID} counter reject
    }
}
EOF
	log "Installed 3proxy kill switch (UID ${PROXY_UID}, port ${port})"
}

write_proxy_conf() {
	local port=${PROXY_PORT:-1080}
	local maxconn=${PROXY_MAXCONN:-512}
	local resolvers=${PROXY_DNS_RESOLVER:-10.255.255.1}
	local raw_ns ns
	local -a ns_list=() valid_ns=()

	if [[ ! $port =~ ^[0-9]+$ ]] || ((port < 1024 || port > 65535)); then
		err "Invalid PROXY_PORT='$port' (expected integer 1024-65535)"
		return 1
	fi
	if [[ ! $maxconn =~ ^[0-9]+$ ]] || ((maxconn < 1)); then
		err "Invalid PROXY_MAXCONN='$maxconn' (expected positive integer)"
		return 1
	fi

	IFS=', ' read -r -a ns_list <<<"$resolvers"
	for raw_ns in "${ns_list[@]}"; do
		ns=${raw_ns//[[:space:]]/}
		[[ -n $ns ]] || continue
		valid_ns+=("$ns")
	done
	if ((${#valid_ns[@]} == 0)); then
		err "PROXY_DNS_RESOLVER must contain at least one DNS server address"
		return 1
	fi

	mkdir -p "$PROXY_CONF_DIR"
	{
		for ns in "${valid_ns[@]}"; do
			printf 'nserver %s\n' "$ns"
		done
		printf 'nscache 65536\n'
		printf 'timeouts 1 5 30 60 180 1800 15 60\n'
		printf 'maxconn %s\n' "$maxconn"
		printf 'auth none\n'
		printf 'auto -p%s -a -u\n' "$port"
	} >"$PROXY_CONF"
	chmod 0644 "$PROXY_CONF"
}

start_proxy() {
	if ! proxy_is_enabled; then
		log "PROXY_ENABLED=false; skipping 3proxy startup"
		return 0
	fi

	local port=${PROXY_PORT:-1080}
	write_proxy_conf

	log "Starting 3proxy mixed proxy (HTTP/SOCKS) on port ${port} as UID=${PROXY_UID}..."
	setpriv --reuid="$PROXY_UID" --regid="$PROXY_GID" --clear-groups --no-new-privs -- \
		/usr/bin/3proxy "$PROXY_CONF" &
	PROXY_PID=$!

	local i
	for ((i = 0; i < 20; i++)); do
		if ! kill -0 "$PROXY_PID" 2>/dev/null; then
			err "3proxy exited prematurely"
			return 1
		fi
		if ss -tlnH "sport = :${port}" 2>/dev/null | grep -q .; then
			log "3proxy ready on port ${port} (PID ${PROXY_PID})"
			return 0
		fi
		sleep 0.25
	done

	if kill -0 "$PROXY_PID" 2>/dev/null; then
		log "3proxy started (PID ${PROXY_PID})"
		return 0
	fi

	err "Timed out waiting for 3proxy to listen on port ${port}"
	return 1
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
	proto=$(effective_windscribe_protocol)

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

# Shared container bootstrap for both windscribe and windscribe-auth.
bootstrap_windscribe_runtime() {
	ensure_tun_device
	setup_runtime_user
	ensure_machine_id
	cleanup_stale_runtime
	sync_windscribe_conf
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
		setpriv --reuid="$(ws_uid)" --regid="$(ws_gid)" --init-groups -- \
		/opt/windscribe/Windscribe &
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

	local i
	if [[ -n $PROXY_PID ]] && kill -0 "$PROXY_PID" 2>/dev/null; then
		kill -TERM "$PROXY_PID" 2>/dev/null || true
		for ((i = 0; i < 6; i++)); do
			kill -0 "$PROXY_PID" 2>/dev/null || break
			sleep 0.25
		done
		kill -KILL "$PROXY_PID" 2>/dev/null || true
		wait "$PROXY_PID" 2>/dev/null || true
	fi

	if [[ ${1:-} == "--disconnect" ]]; then
		run_ws_cli disconnect >/dev/null 2>&1 || true
	fi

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
