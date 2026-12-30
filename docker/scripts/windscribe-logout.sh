#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

main() {
	local standalone=0
	if [[ ${1:-} == "--standalone" ]]; then
		standalone=1
		shift
	elif ! pgrep -f '^/opt/windscribe/Windscribe' >/dev/null 2>&1 &&
		! pgrep -f '/usr/local/bin/windscribe-entrypoint([[:space:]]|$)' >/dev/null 2>&1; then
		standalone=1
	fi

	if ((standalone)); then
		trap 'stop_daemons' EXIT
		trap 'exit 130' INT
		trap 'exit 143' TERM

		log "Starting temporary Windscribe daemons for logout..."
		ensure_tun_device
		setup_runtime_user
		ensure_machine_id
		cleanup_stale_runtime
		sync_windscribe_conf
		start_helper
		start_engine
	elif ! run_ws_cli status >/dev/null 2>&1; then
		log "Waiting for running container's Windscribe engine to finish starting..."
		wait_for_engine_ipc
	fi

	local login_state=""
	wait_for_login_settled login_state || true
	if [[ $login_state != "Logged in" ]]; then
		log "Not logged in (state: ${login_state:-unknown}); nothing to log out."
		exit 0
	fi

	run_ws_cli logout "$@"
	log "Logged out of Windscribe."
}

main "$@"
