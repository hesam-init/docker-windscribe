#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

run_standalone_daemons() {
	local boot_log="/tmp/windscribe-standalone.$$.log"
	trap 'rm -f "'"$boot_log"'"; stop_daemons >/dev/null 2>&1 || true' EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM

	if ! {
		setup_runtime_user
		sync_shared_auth
		ensure_machine_id
		cleanup_stale_runtime
		sync_windscribe_conf
		start_helper
		start_engine
		local login_state=""
		wait_for_login_settled login_state 15 || true
	} >"$boot_log" 2>&1; then
		cat "$boot_log" >&2
		return 1
	fi
}

if [[ ${1:-} == "--standalone" ]]; then
	shift
	run_standalone_daemons
	exec_rc=0
	if [[ ${1:-} == "--sh" ]]; then
		shift
		/bin/sh -c "$@" || exec_rc=$?
	else
		run_ws_cli "$@" || exec_rc=$?
	fi
	exit "$exec_rc"
fi

if [[ $(id -u) -eq $(ws_uid) ]]; then
	exec env HOME="$WS_HOME" XDG_RUNTIME_DIR="$(ws_runtime_dir)" \
		/usr/bin/windscribe-cli "$@"
fi

exec env HOME="$WS_HOME" XDG_RUNTIME_DIR="$(ws_runtime_dir)" \
	setpriv --reuid="$(ws_uid)" --regid="$(ws_gid)" --init-groups -- \
	/usr/bin/windscribe-cli "$@"
