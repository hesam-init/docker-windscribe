#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=lib/common.sh
source /usr/local/lib/docker-windscribe/common.sh

exec env HOME="$WS_HOME" XDG_RUNTIME_DIR="$(ws_runtime_dir)" \
	gosu "$WS_USER" /usr/bin/windscribe-cli "$@"
