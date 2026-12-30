#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

handle_startup_auth() {
	local login_state=""

	if ! wait_for_login_settled login_state; then
		err "Failed to determine Windscribe login state."
		return 1
	fi
	log "Current Windscribe login state: ${login_state:-unknown}"

	case "$login_state" in
	"Logged in")
		apply_vpn_preferences
		auto_connect_if_configured
		;;
	"Logging in" | "Logging out")
		warn "Windscribe login state did not settle in time (still '${login_state}'); skipping startup VPN setup."
		warn "Check 'make status' shortly, or run 'make login' if authentication is needed."
		;;
	Error:*)
		warn "Windscribe session restore failed (${login_state}). Run 'make login' in your terminal to authenticate."
		;;
	*)
		log "Not logged in. Run 'make login' in your terminal to authenticate."
		;;
	esac
}

shutdown_handler() {
	log "Received shutdown signal; stopping Windscribe cleanly..."
	stop_daemons --disconnect
	exit 0
}

main() {
	trap shutdown_handler SIGTERM SIGINT

	ensure_tun_device
	setup_runtime_user
	sync_shared_auth
	ensure_machine_id
	cleanup_stale_runtime
	setup_proxy_kill_switch
	sync_windscribe_conf
	setup_lan_routes

	start_helper
	start_engine
	start_proxy
	handle_startup_auth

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
