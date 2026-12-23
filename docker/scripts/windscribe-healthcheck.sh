#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

pgrep -f '^/opt/windscribe/helper' >/dev/null 2>&1 || {
	err "Windscribe helper daemon is not running"
	exit 1
}

pgrep -f '^/opt/windscribe/Windscribe' >/dev/null 2>&1 || {
	err "Windscribe engine daemon is not running"
	exit 1
}

status_out=$(/usr/local/bin/windscribe-exec status 2>&1) || {
	err "Windscribe CLI status check failed: ${status_out}"
	exit 1
}

conn_line=$(printf '%s\n' "$status_out" | awk -F: '$1 == "Connection" { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }')
inet_line=$(printf '%s\n' "$status_out" | awk -F: '$1 == "Internet" { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }')

require_connected=$(normalize_bool "${WINDSCRIBE_HEALTHCHECK_REQUIRE_CONNECTED:-false}") || require_connected="false"
if [[ $require_connected == "true" && $conn_line != Connected\ to* ]]; then
	err "VPN is not connected (Connection: ${conn_line:-unknown})"
	exit 1
fi

if [[ $conn_line == Connected\ to* && $inet_line == *Unavailable* ]]; then
	err "VPN reports connected (${conn_line}) but Internet is Unavailable"
	exit 1
fi

exit 0
