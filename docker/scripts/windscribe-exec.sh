#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

if [[ $(id -u) -eq $(ws_uid) ]]; then
	exec env HOME="$WS_HOME" XDG_RUNTIME_DIR="$(ws_runtime_dir)" \
		/usr/bin/windscribe-cli "$@"
fi

exec env HOME="$WS_HOME" XDG_RUNTIME_DIR="$(ws_runtime_dir)" \
	setpriv --reuid="$(ws_uid)" --regid="$(ws_gid)" --init-groups -- \
	/usr/bin/windscribe-cli "$@"
