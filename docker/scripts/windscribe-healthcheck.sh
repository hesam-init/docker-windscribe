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

if proxy_is_enabled; then
	pgrep -f '^/usr/bin/3proxy' >/dev/null 2>&1 || {
		err "3proxy daemon is not running"
		exit 1
	}
fi

status_out=$(/usr/local/bin/windscribe-exec status 2>&1) || {
	err "Windscribe CLI status check failed: ${status_out}"
	exit 1
}

login_line=$(printf '%s\n' "$status_out" | awk -F: '$1 == "Login" { sub(/^[^:]*:[[:space:]]*/, ""); gsub(/[[:space:]]+$/, ""); print; exit }')
if [[ $login_line != "Logged in" ]]; then
	err "Windscribe is not logged in (Login: ${login_line:-unknown})"
	exit 1
fi

conn_line=$(printf '%s\n' "$status_out" | awk -F: '$1 == "Connection" { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }')
inet_line=$(printf '%s\n' "$status_out" | awk -F: '$1 == "Internet" { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }')

if [[ $conn_line == Connected\ to* && $inet_line == *Unavailable* ]]; then
	err "VPN reports connected (${conn_line}) but Internet is Unavailable"
	exit 1
fi

exit 0
