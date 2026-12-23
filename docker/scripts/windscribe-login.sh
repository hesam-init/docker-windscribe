#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

main() {
	if [[ -n ${WINDSCRIBE_AUTH_SEED_DIR:-} ]]; then
		err "This container uses a read-only shared auth seed (${WINDSCRIBE_AUTH_SEED_DIR}); do not log in inside it directly."
		err "Run 'make login' on the host to authenticate into shared ./data, then restart this container."
		exit 1
	fi

	local standalone=0
	if [[ ${1:-} == "--standalone" ]] || {
		! pgrep -f '^/opt/windscribe/Windscribe' >/dev/null 2>&1 &&
			! pgrep -f '/usr/local/bin/windscribe-entrypoint([[:space:]]|$)' >/dev/null 2>&1
	}; then
		standalone=1
	fi

	if ((standalone)); then
		trap 'stop_daemons' EXIT
		trap 'exit 130' INT
		trap 'exit 143' TERM

		log "Container is not running; starting temporary Windscribe daemons for login..."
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

	if [[ ! -t 0 ]]; then
		warn "Stdin is not a TTY; interactive prompts (CAPTCHA / 2FA) require 'make login' in a terminal."
	fi

	local login_state=""
	wait_for_login_settled login_state || true
	if [[ $login_state == "Logged in" ]]; then
		log "Already logged in to Windscribe. Run 'make logout' first if you want to switch accounts."
		exit 0
	elif [[ $login_state == "Logging in" || $login_state == "Logging out" ]]; then
		warn "Windscribe is still transitioning ('${login_state}'). Check 'make status' or retry in a moment."
		exit 1
	fi

	if [[ -n ${WINDSCRIBE_USERNAME:-} && -n ${WINDSCRIBE_PASSWORD:-} ]]; then
		log "Logging in with WINDSCRIBE_USERNAME/WINDSCRIBE_PASSWORD from .env..."
		log "If Windscribe shows an ASCII CAPTCHA or asks for 2FA, enter the answer below."
		run_ws_cli login "$WINDSCRIBE_USERNAME" "$WINDSCRIBE_PASSWORD"
	elif [[ -n ${WINDSCRIBE_USERNAME:-} ]]; then
		log "Logging in as '${WINDSCRIBE_USERNAME}' (enter password and any CAPTCHA/2FA below)..."
		run_ws_cli login "$WINDSCRIBE_USERNAME"
	else
		log "Interactive login (enter username, password, and any CAPTCHA/2FA below)..."
		run_ws_cli login
	fi

	if ((standalone)); then
		log "Login saved to /data. Start the container with 'make up'."
	else
		apply_vpn_preferences

		local auto_connect
		auto_connect=$(normalize_bool "${WINDSCRIBE_AUTO_CONNECT:-true}") || auto_connect="false"
		if [[ $auto_connect == "true" && -n ${WINDSCRIBE_LOCATION:-} ]]; then
			auto_connect_if_configured
		else
			log "Login complete. Next: run 'make servers', 'make connect LOC=best', and 'make status'."
		fi
	fi
}

main "$@"
