#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

usage() {
	printf 'Usage: %s [login|--login|logout|--logout]\n' "$(basename "$0")" >&2
}

do_logout() {
	local login_state=""
	wait_for_login_settled login_state || true

	case "$login_state" in
	"Logged in")
		log "Logging out of Windscribe..."
		run_ws_cli logout
		stop_daemons
		log "Logged out of Windscribe and cleared saved session from /data."
		;;
	"Logging in" | "Logging out")
		err "Windscribe is still transitioning ('${login_state}'). Retry in a moment."
		exit 1
		;;
	*)
		if has_saved_auth_session; then
			run_ws_cli logout >/dev/null 2>&1 || true
		fi
		stop_daemons
		log "Already logged out of Windscribe."
		;;
	esac
}

do_login() {
	if [[ ! -t 0 ]]; then
		warn "Stdin is not a TTY; interactive prompts (CAPTCHA / 2FA) require 'make login' in a terminal."
	fi

	local login_state=""
	wait_for_login_settled login_state || true
	if [[ $login_state == "Logged in" ]]; then
		stop_daemons
		log "Already logged in to Windscribe. Run 'make logout' first if you want to switch accounts."
		exit 0
	elif [[ $login_state == "Logging in" || $login_state == "Logging out" ]]; then
		err "Windscribe is still transitioning ('${login_state}'). Retry in a moment."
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

	login_state=""
	wait_for_login_settled login_state || true
	if [[ $login_state != "Logged in" ]]; then
		err "Windscribe login did not complete (state: '${login_state:-unknown}')."
		exit 1
	fi

	stop_daemons
	if ! has_saved_auth_session; then
		err "Login succeeded, but no persisted session (authHash) was written to ${WS_STATE_CONF}."
		exit 1
	fi

	log "Login saved to /data. Start the container with 'make up'."
}

main() {
	local action="login"
	case "${1:-}" in
	"" | login | --login)
		action="login"
		;;
	logout | --logout)
		action="logout"
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		err "Unknown option '$1'"
		usage
		exit 2
		;;
	esac

	trap 'stop_daemons' EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM

	log "Starting Windscribe auth helper and engine..."
	bootstrap_windscribe_runtime
	start_helper
	start_engine

	if [[ $action == "logout" ]]; then
		do_logout
	else
		do_login
	fi
}

main "$@"
