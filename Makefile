# Builds the Windscribe CLI image with BuildKit (`DOCKER_BUILDKIT=1 docker build`) and manages
# the container & CLI.
# `docker compose build` is also supported; `make build` defaults to `--network host` so local host
# proxies/mirrors work cleanly without Buildx Bake entitlement errors.
#
# Run `make help` for the full list of commands and options.

# Safely read individual non-secret keys from .env without `include` so passwords
# containing `#` or `$` are never interpreted by GNU Make.
env_val = $(shell [ -f .env ] && awk -F= -v k="$(1)" '$$1==k {sub(/^[^=]*=/,""); sub(/\r$$/,""); print; exit}' .env)

FEDORA_VERSION        ?= $(or $(strip $(call env_val,FEDORA_VERSION)),45)
DOCKER_REGISTRY       ?= $(strip $(call env_val,DOCKER_REGISTRY))
FEDORA_MIRROR         ?= $(strip $(call env_val,FEDORA_MIRROR))
WINDSCRIBE_VERSION    ?= $(or $(strip $(call env_val,WINDSCRIBE_VERSION)),2.26.9)
WINDSCRIBE_ARCH       ?= $(strip $(call env_val,WINDSCRIBE_ARCH))
WINDSCRIBE_SHA256     ?= $(strip $(call env_val,WINDSCRIBE_SHA256))
PROXY_PORT            ?= $(or $(strip $(call env_val,PROXY_PORT)),1080)
WINDSCRIBE_PROTOCOL   ?= $(strip $(call env_val,WINDSCRIBE_PROTOCOL))
WINDSCRIBE_PROXY_SET  ?= $(or $(if $(strip $(WINDSCRIBE_PROXY)),1),$(shell [ -f .env ] && awk -F= '$$1=="WINDSCRIBE_PROXY" {sub(/^[^=]*=/,""); sub(/\r$$/,""); gsub(/^[[:space:]]+|[[:space:]]+$$/,""); if (length($$0) > 0) print "1"; exit}' .env))

export FEDORA_VERSION DOCKER_REGISTRY FEDORA_MIRROR WINDSCRIBE_VERSION WINDSCRIBE_ARCH WINDSCRIBE_SHA256

ARGS ?=
IMAGE := windscribe-cli:$(WINDSCRIBE_VERSION)
DOCKER_DIR := docker
DOCKER_BUILD_NETWORK ?= host
DOCKER_BUILD := DOCKER_BUILDKIT=1 docker build --network $(DOCKER_BUILD_NETWORK) \
	--build-arg FEDORA_VERSION="$(FEDORA_VERSION)" \
	--build-arg DOCKER_REGISTRY="$(DOCKER_REGISTRY)" \
	--build-arg FEDORA_MIRROR="$(FEDORA_MIRROR)" \
	--build-arg WINDSCRIBE_VERSION="$(WINDSCRIBE_VERSION)" \
	--build-arg WINDSCRIBE_ARCH="$(WINDSCRIBE_ARCH)" \
	--build-arg WINDSCRIBE_SHA256="$(WINDSCRIBE_SHA256)" $(ARGS)

COMPOSE_BIN ?= $(shell docker compose version >/dev/null 2>&1 && echo 'docker compose' || echo docker-compose)
COMPOSE_PROJECT ?= docker-windscribe
COMPOSE = $(COMPOSE_BIN) -p $(COMPOSE_PROJECT) -f compose.yaml
SERVICE ?= windscribe
AUTH_SERVICE ?= windscribe-auth
WS_STATE_CONF ?= data/.config/Windscribe/Windscribe2.conf
EXEC_TTY := $(shell [ -t 0 ] && echo "" || echo "-T")
CHECK_SAVED_AUTH = [ -f "$(WS_STATE_CONF)" ] && auth_hash=$$(awk '/^[[:space:]]*\[.*\][[:space:]]*$$/{s=$$0; sub(/^[[:space:]]*\[/,"",s); sub(/\][[:space:]]*$$/,"",s); in_sec=(s=="General"); next} in_sec && /^[[:space:]]*authHash[[:space:]]*=/{v=$$0; sub(/^[^=]*=/,"",v); sub(/\r$$/,"",v); gsub(/^[[:space:]]+|[[:space:]]+$$/,"",v); print v; exit}' "$(WS_STATE_CONF)") && [ -n "$$auth_hash" ] && [ "$$auth_hash" != '""' ] && [ "$$auth_hash" != "@Invalid()" ]

# Optional arguments for CLI targets
LOC ?=
PROTO ?=
STATIC ?=
ifeq ($(origin PROTO),command line)
CONNECT_PROTO := $(strip $(PROTO))
else ifneq ($(strip $(WINDSCRIBE_PROXY_SET)),)
CONNECT_PROTO := $(shell printf '%s\n' "$(strip $(or $(PROTO),$(WINDSCRIBE_PROTOCOL)))" | awk '{p=tolower($$0); if (p ~ /^tcp:[1-9][0-9]*$$/) {split(p,a,":"); if (a[2]+0 >= 1 && a[2]+0 <= 65535) {print p; exit}} print "tcp:443"}')
else
CONNECT_PROTO := $(or $(strip $(PROTO)),$(strip $(WINDSCRIBE_PROTOCOL)))
endif
TYPE ?=
FILTER ?=
PRO ?=
AVAILABLE ?=
SORT ?= ping
COUNT ?= 2
TIMEOUT ?= 2
WORKERS ?= 50
STATE ?=
FIREWALL ?=
MODE ?=
IP ?=
HOST ?= 127.0.0.1
CMD ?=
ifeq ($(origin USER),command line)
SHELL_USER ?= $(or $(strip $(USER)),windscribe)
else
SHELL_USER ?= windscribe
endif

.PHONY: all build build-no-cache clean up down restart logs ps config config-print \
        login logout clear-data servers servers-ping status connect disconnect \
        firewall protocols ports ip ip-rotate ip-fav ip-unfav amneziawg keylimit \
        test-proxy cli shell help

all: build

build:
	$(DOCKER_BUILD) -f $(DOCKER_DIR)/Dockerfile -t $(IMAGE) $(CURDIR)/$(DOCKER_DIR)

build-no-cache:
	$(MAKE) build ARGS="$(ARGS) --no-cache"

# Fails for an image that a container still uses; `make down` first
clean:
	docker image rm $(IMAGE)

up:
	@if ! ( $(CHECK_SAVED_AUTH) ); then \
		echo "Error: You are not logged in to Windscribe (no saved session found in $(WS_STATE_CONF))." >&2; \
		echo "Please run 'make login' first before starting the container with 'make up'." >&2; \
		exit 1; \
	fi
	mkdir -p data
	$(COMPOSE) up -d

down:
	$(COMPOSE) --profile auth down

restart:
	$(COMPOSE) restart

logs:
	$(COMPOSE) logs -f

ps:
	$(COMPOSE) ps

config:
	$(COMPOSE) --profile auth config --quiet && echo "Compose configuration is valid."

# Prints resolved config (includes values loaded from .env)
config-print:
	$(COMPOSE) --profile auth config

# Interactive login via the dedicated windscribe-auth container.
# Uses WINDSCRIBE_USERNAME / WINDSCRIBE_PASSWORD from .env if set, prompts otherwise,
# and renders ASCII CAPTCHA / 2FA prompts in the terminal.
login:
	@mkdir -p data
	@cid=$$($(COMPOSE) ps -q $(SERVICE) 2>/dev/null); \
	if [ -n "$$cid" ]; then \
		state=$$(docker inspect -f '{{.State.Running}} {{.State.Restarting}}' "$$cid" 2>/dev/null || true); \
		case "$$state" in \
			*true*) \
				echo "Error: Container '$(SERVICE)' is currently running or restarting." >&2; \
				echo "Check 'make status', or run 'make logout' / 'make down' before running 'make login'." >&2; \
				exit 1 ;; \
		esac; \
	fi
	$(COMPOSE) --profile auth run --rm --no-deps $(EXEC_TTY) $(AUTH_SERVICE)

# Disconnect, log out, and stop the container (or log out via windscribe-auth if stopped).
logout:
	@cid=$$($(COMPOSE) ps -q $(SERVICE) 2>/dev/null); \
	if [ -n "$$cid" ] && [ "$$(docker inspect -f '{{.State.Running}}' "$$cid" 2>/dev/null)" = "true" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec logout $(FIREWALL); \
		$(COMPOSE) --profile auth down; \
		echo "Logged out and stopped '$(SERVICE)'. Run 'make login' before starting again with 'make up'."; \
	else \
		if [ -n "$$cid" ]; then \
			$(COMPOSE) --profile auth down; \
		fi; \
		if ( $(CHECK_SAVED_AUTH) ); then \
			$(COMPOSE) --profile auth run --rm --no-deps $(EXEC_TTY) $(AUTH_SERVICE) --logout; \
		else \
			echo "Already logged out (no saved Windscribe session found in ./data)."; \
		fi; \
	fi

# Log out (best effort), stop container, and wipe all persisted credentials/config/data.
clear-data:
	-@if [ -n "$$($(COMPOSE) ps -q $(SERVICE) 2>/dev/null)" ]; then \
		$(COMPOSE) exec -T $(SERVICE) /usr/local/bin/windscribe-exec logout >/dev/null 2>&1 || true; \
		$(COMPOSE) --profile auth down; \
	fi
	@if [ -d data ]; then \
		find data -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || \
			docker run --rm -v "$(CURDIR)/data:/data" --entrypoint /bin/sh $(IMAGE) -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +' 2>/dev/null || \
			true; \
	fi
	@echo "Windscribe data cleared. Run 'make login' and 'make up' to sign in again."

# List Windscribe servers. Optional: TYPE=fav|static, PRO=true|false, FILTER=<pattern>
servers:
	@pro=$$(printf '%s' "$(strip $(PRO))" | tr '[:upper:]' '[:lower:]'); \
	case "$$pro" in \
		""|all) pro="all" ;; \
		yes|true|1|on|only) pro="only" ;; \
		no|false|0|off|free|none) pro="no" ;; \
		*) echo "Invalid PRO='$(strip $(PRO))' (expected true|false|all)" >&2; exit 1 ;; \
	esac; \
	out=$$($(COMPOSE) exec -T $(SERVICE) /usr/local/bin/windscribe-exec locations $(TYPE)) || exit $$?; \
	if [ "$$pro" = "only" ]; then \
		out=$$(printf '%s\n' "$$out" | grep -F '(Pro)' || true); \
	elif [ "$$pro" = "no" ]; then \
		out=$$(printf '%s\n' "$$out" | grep -Fv '(Pro)' || true); \
	fi; \
	if [ -n "$(strip $(FILTER))" ]; then \
		out=$$(printf '%s\n' "$$out" | grep -i -- "$(FILTER)" || true); \
	fi; \
	[ -n "$$out" ] && printf '%s\n' "$$out" || true

# List Windscribe servers with live ping latency (measured from host for direct RTT).
# Optional: TYPE=fav|static, PRO=true|false, FILTER=<pattern>, AVAILABLE=true, SORT=ping|name, COUNT=2, TIMEOUT=2
servers-ping:
	@avail=$$(printf '%s' "$(strip $(AVAILABLE))" | tr '[:upper:]' '[:lower:]'); \
	avail_flag=""; \
	case "$$avail" in \
		""|false|0|no|off) ;; \
		true|1|yes|on) avail_flag="--available" ;; \
		*) echo "Invalid AVAILABLE='$(strip $(AVAILABLE))' (expected true|false)" >&2; exit 1 ;; \
	esac; \
	python3 scripts/windscribe-servers-ping.py \
		--conf "$(CURDIR)/data/.config/Windscribe/Windscribe2.conf" \
		--compose-cmd "$(COMPOSE)" \
		--service "$(SERVICE)" \
		$(if $(strip $(TYPE)),--type "$(strip $(TYPE))",) \
		$(if $(strip $(PRO)),--pro "$(strip $(PRO))",) \
		$(if $(strip $(FILTER)),--filter "$(strip $(FILTER))",) \
		$$avail_flag \
		--sort "$(SORT)" \
		--count "$(COUNT)" \
		--timeout "$(TIMEOUT)" \
		--workers "$(WORKERS)"

status:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec status

# Connect VPN (defaults protocol to WINDSCRIBE_PROTOCOL from .env unless PROTO= is passed).
# Examples:
#   make connect
#   make connect LOC=best
#   make connect LOC="New York" PROTO=wireguard:443
#   make connect PROTO=
#   make connect STATIC="Dallas"
connect:
	@if [ -n "$(strip $(STATIC))" ] && [ -n "$(CONNECT_PROTO)" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec connect static "$(STATIC)" "$(CONNECT_PROTO)"; \
	elif [ -n "$(strip $(STATIC))" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec connect static "$(STATIC)"; \
	elif [ -n "$(strip $(LOC))" ] && [ -n "$(CONNECT_PROTO)" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec connect "$(LOC)" "$(CONNECT_PROTO)"; \
	elif [ -n "$(strip $(LOC))" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec connect "$(LOC)"; \
	elif [ -n "$(CONNECT_PROTO)" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec connect "$(CONNECT_PROTO)"; \
	else \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec connect; \
	fi

disconnect:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec disconnect

firewall:
	@if [ -z "$(strip $(STATE))" ]; then \
		echo "Usage: make firewall STATE=on|off"; \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec status | grep -i '^Firewall:' || true; \
	else \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec firewall "$(STATE)"; \
	fi

# List all supported VPN protocols and their available ports.
protocols:
	@$(COMPOSE) exec -T $(SERVICE) sh -c \
	'protos=$$(/usr/local/bin/windscribe-exec ports --help 2>/dev/null | sed -n "s/^[[:space:]]*protocol[[:space:]]\+//p" | head -n 1 | tr "," " "); '\
	'[ -n "$$protos" ] || protos="wireguard udp tcp stealth wstunnel"; '\
	'header=0; '\
	'for p in $$protos; do '\
	'  ports=$$(/usr/local/bin/windscribe-exec ports "$$p" 2>&1) || { printf "%s\n" "$$ports" >&2; exit 1; }; '\
	'  if [ "$$header" -eq 0 ]; then '\
	'    printf "%-10s  %s\n" "PROTOCOL" "PORTS"; '\
	'    printf "%-10s  %s\n" "----------" "------------------------------------------------------------"; '\
	'    header=1; '\
	'  fi; '\
	'  printf "%-10s  %s\n" "$$p" "$$ports"; '\
	'done'

ports:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec ports $(or $(strip $(PROTO)),wireguard)

ip:
	@$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) curl -fsS --max-time 10 https://api.ipify.org; echo ""

ip-rotate:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec ip rotate

ip-fav:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec ip fav

ip-unfav:
	@test -n "$(strip $(IP))" || { echo "Usage: make ip-unfav IP=1.2.3.4"; exit 1; }
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec ip unfav "$(IP)"

amneziawg:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec amneziawg

keylimit:
	@test -n "$(strip $(MODE))" || { echo "Usage: make keylimit MODE=keep|delete"; exit 1; }
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec keylimit "$(MODE)"

test-proxy:
	@echo "Testing 3proxy HTTP proxy http://$(HOST):$(PROXY_PORT)..."; \
	curl -fsS --max-time 10 --proxy "http://$(HOST):$(PROXY_PORT)" https://api.ipify.org; echo ""; \
	echo "Testing 3proxy SOCKS5 proxy socks5h://$(HOST):$(PROXY_PORT)..."; \
	curl -fsS --max-time 10 --proxy "socks5h://$(HOST):$(PROXY_PORT)" https://api.ipify.org; echo ""

cli:
	@test -n "$(strip $(CMD))" || { echo "Usage: make cli CMD=\"status\""; exit 1; }
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/windscribe-exec $(CMD)

shell:
	$(COMPOSE) exec -it -u $(SHELL_USER) $(SERVICE) /bin/bash

help:
	@echo "docker-windscribe commands:"
	@echo "  Build & lifecycle:"
	@echo "    make build              Build $(IMAGE) (FEDORA_VERSION=$(FEDORA_VERSION), WINDSCRIBE_VERSION=$(WINDSCRIBE_VERSION))"
	@echo "    make build-no-cache     Rebuild ignoring Docker cache"
	@echo "    make clean              Remove $(IMAGE)"
	@echo "    make up / down / restart  Start (requires prior login), stop, or restart windscribe"
	@echo "    make logs / ps"
	@echo "    make config             Validate compose.yaml quietly (safe, no credential output)"
	@echo "    make config-print       Print the resolved compose config (includes .env values)"
	@echo ""
	@echo "  Auth & data:"
	@echo "    make login              Interactive login via windscribe-auth container (supports CAPTCHA & 2FA)"
	@echo "    make logout             Log out and stop windscribe (or log out via windscribe-auth if stopped)"
	@echo "    make clear-data         Log out, stop container, and wipe ./data credentials & config"
	@echo ""
	@echo "  VPN & proxy operations:"
	@echo "    make servers            List locations (TYPE=fav|static, PRO=true|false, FILTER=US)"
	@echo "    make servers-ping       List servers with live ping (PRO=true|false, FILTER=US, AVAILABLE=true, SORT=ping|name)"
	@echo "    make status             Show Windscribe status"
	@echo "    make connect            Connect (LOC=best|\"New York\", PROTO=udp:54783 [default: WINDSCRIBE_PROTOCOL], STATIC=Dallas)"
	@echo "    make disconnect         Disconnect VPN"
	@echo "    make firewall           Toggle firewall (STATE=on|off)"
	@echo "    make protocols          List all supported protocols and their ports"
	@echo "    make ports              List protocol ports (PROTO=wireguard|stealth|...)"
	@echo "    make ip                 Show external IP from inside container"
	@echo "    make ip-rotate / ip-fav / ip-unfav IP=..."
	@echo "    make amneziawg          List AmneziaWG censorship presets"
	@echo "    make keylimit           Set WireGuard key limit behavior (MODE=keep|delete)"
	@echo "    make test-proxy         Test 3proxy mixed proxy (HOST=127.0.0.1, e.g. HOST=192.168.0.10, port $(PROXY_PORT) HTTP/SOCKS5)"
	@echo "    make cli CMD=\"...\"      Run arbitrary windscribe-cli subcommand"
	@echo "    make shell              Open shell in container (SHELL_USER=windscribe|root)"
