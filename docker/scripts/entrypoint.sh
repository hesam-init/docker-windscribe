#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

handle_startup_auth() {
	local login_state auto_login login_out

	login_state=$(ws_status_field "Login" || true)
	log "Current Windscribe login state: ${login_state:-unknown}"

	if [[ $login_state != "Logged in" ]]; then
		auto_login=$(normalize_bool "${WINDSCRIBE_AUTO_LOGIN:-true}") || auto_login="true"
		if [[ $auto_login == "true" && -n ${WINDSCRIBE_USERNAME:-} && -n ${WINDSCRIBE_PASSWORD:-} ]]; then
			log "Attempting non-interactive login for '${WINDSCRIBE_USERNAME}'..."
			if login_out=$(run_ws_cli login "$WINDSCRIBE_USERNAME" "$WINDSCRIBE_PASSWORD" </dev/null 2>&1); then
				log "Auto-login succeeded."
				login_state="Logged in"
			else
				warn "Auto-login could not complete: ${login_out}"
				warn "If a CAPTCHA or 2FA code is required, run 'make login' in your terminal."
			fi
		else
			log "Not logged in. Run 'make login' in your terminal to authenticate."
		fi
	fi

	if [[ $login_state == "Logged in" ]]; then
		apply_vpn_preferences
		auto_connect_if_configured
	fi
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
	ensure_machine_id
	cleanup_stale_runtime
	sync_windscribe_conf
	setup_lan_routes

	start_helper
	start_engine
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
		sleep 2 &
		wait $! || true
	done
}

main "$@"
