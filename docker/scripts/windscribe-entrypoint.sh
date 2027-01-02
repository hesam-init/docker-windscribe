#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

require_saved_auth_session() {
	if ! has_saved_auth_session; then
		err "No Windscribe login session found in ${WS_STATE_CONF}."
		err "Authentication is required before starting this container. Run 'make login' first, then 'make up'."
		exit 1
	fi
}

require_authenticated_session() {
	local login_state=""

	if ! wait_for_login_settled login_state; then
		err "Failed to determine Windscribe login state."
		return 1
	fi
	log "Current Windscribe login state: ${login_state:-unknown}"

	case "$login_state" in
	"Logged in")
		return 0
		;;
	"Logging in" | "Logging out")
		err "Windscribe login state did not settle in time (still '${login_state}')."
		err "Check network/WINDSCRIBE_PROXY connectivity, or re-authenticate with 'make down && make login'."
		return 1
		;;
	Error:*)
		err "Windscribe session restore failed (${login_state})."
		err "Run 'make down && make login' in your terminal to authenticate before starting the container."
		return 1
		;;
	*)
		err "Windscribe is not logged in (state: '${login_state:-unknown}')."
		err "Run 'make down && make login' in your terminal to authenticate before starting the container."
		return 1
		;;
	esac
}

shutdown_handler() {
	log "Received shutdown signal; stopping Windscribe cleanly..."
	stop_daemons --disconnect
	exit 0
}

main() {
	trap 'stop_daemons' EXIT
	trap shutdown_handler SIGTERM SIGINT

	require_saved_auth_session

	bootstrap_windscribe_runtime
	setup_proxy_kill_switch
	setup_lan_routes

	start_helper
	start_engine
	require_authenticated_session

	apply_vpn_preferences
	start_proxy
	auto_connect_if_configured

	while true; do
		if ! kill -0 "$HELPER_PID" 2>/dev/null; then
			err "Windscribe helper (PID ${HELPER_PID}) exited unexpectedly"
			exit 1
		fi
		if ! kill -0 "$ENGINE_PID" 2>/dev/null; then
			err "Windscribe engine (PID ${ENGINE_PID}) exited unexpectedly"
			exit 1
		fi
		if [[ -n $PROXY_PID ]] && ! kill -0 "$PROXY_PID" 2>/dev/null; then
			err "3proxy (PID ${PROXY_PID}) exited unexpectedly"
			exit 1
		fi
		sleep 2 &
		wait $! || true
	done
}

main "$@"
