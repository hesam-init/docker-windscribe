# Builds the Windscribe CLI image with plain `docker build` and manages the container & CLI.
# `docker compose build` is not used: Compose builds through bake, which refuses `network: host`
# unless explicitly allowed.
#
# Run `make help` for the full list of commands and options.

export PWD := $(CURDIR)

# Safely read individual non-secret keys from .env without `include` so passwords
# containing `#` or `$` are never interpreted by GNU Make.
env_val = $(shell [ -f .env ] && awk -F= -v k="$(1)" '$$1==k {sub(/^[^=]*=/,""); sub(/\r$$/,""); print; exit}' .env)

DEBIAN_VERSION        ?= $(or $(strip $(call env_val,DEBIAN_VERSION)),trixie-slim)
DOCKER_REGISTRY       ?= $(strip $(call env_val,DOCKER_REGISTRY))
APT_REGISTRY          ?= $(strip $(call env_val,APT_REGISTRY))
WINDSCRIBE_VERSION    ?= $(or $(strip $(call env_val,WINDSCRIBE_VERSION)),2.25.8)
WINDSCRIBE_ARCH       ?= $(or $(strip $(call env_val,WINDSCRIBE_ARCH)),amd64)
WINDSCRIBE_PROXY_MODE ?= $(or $(strip $(call env_val,WINDSCRIBE_PROXY_MODE)),SOCKS)
WINDSCRIBE_PROXY_PORT ?= $(or $(strip $(call env_val,WINDSCRIBE_PROXY_PORT)),1080)

export DEBIAN_VERSION DOCKER_REGISTRY APT_REGISTRY WINDSCRIBE_VERSION WINDSCRIBE_ARCH

ARGS ?=
IMAGE := windscribe-cli:latest
DOCKER_DIR := docker
DOCKER_BUILD := docker build --network host \
	--build-arg DEBIAN_VERSION="$(DEBIAN_VERSION)" \
	--build-arg DOCKER_REGISTRY="$(DOCKER_REGISTRY)" \
	--build-arg APT_REGISTRY="$(APT_REGISTRY)" \
	--build-arg WINDSCRIBE_VERSION="$(WINDSCRIBE_VERSION)" \
	--build-arg WINDSCRIBE_ARCH="$(WINDSCRIBE_ARCH)" $(ARGS)

COMPOSE_BIN ?= $(shell docker compose version >/dev/null 2>&1 && echo 'docker compose' || echo docker-compose)
COMPOSE_PROJECT ?= docker-windscribe
COMPOSE = $(COMPOSE_BIN) -p $(COMPOSE_PROJECT) -f docker-compose.yml
SERVICE ?= windscribe
EXEC_TTY := $(shell [ -t 0 ] && echo "" || echo "-T")

# Optional arguments for CLI targets
LOC ?=
PROTO ?=
STATIC ?=
TYPE ?=
FILTER ?=
AVAILABLE ?=
SORT ?= ping
COUNT ?= 2
TIMEOUT ?= 2
WORKERS ?= 50
STATE ?=
FIREWALL ?=
MODE ?=
IP ?=
CMD ?=
USER ?= wsuser

.PHONY: all build build-no-cache clean up down restart logs ps config \
        login logout clear-data servers servers-ping status connect disconnect \
        firewall ports ip ip-rotate ip-fav ip-unfav amneziawg keylimit \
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
	mkdir -p data
	$(COMPOSE) up -d

down:
	$(COMPOSE) down

restart:
	$(COMPOSE) restart

logs:
	$(COMPOSE) logs -f

ps:
	$(COMPOSE) ps

config:
	$(COMPOSE) config

# Interactive login: uses WINDSCRIBE_USERNAME / WINDSCRIBE_PASSWORD from .env if set,
# prompts otherwise, and renders ASCII CAPTCHA / 2FA prompts in the terminal.
# Works whether the container is already running (`exec`) or stopped (`run --rm`).
login:
	@mkdir -p data
	@cid=$$($(COMPOSE) ps -q $(SERVICE) 2>/dev/null); \
	if [ -n "$$cid" ] && [ "$$(docker inspect -f '{{.State.Running}}' "$$cid" 2>/dev/null)" = "true" ]; then \
		$(COMPOSE) exec -it $(SERVICE) /usr/local/bin/login.sh; \
	else \
		$(COMPOSE) run --rm --no-deps -it $(SERVICE) /usr/local/bin/login.sh --standalone; \
	fi

# Disconnect + logout. Pass FIREWALL=on to keep the firewall enabled after logout.
logout:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli logout $(FIREWALL)

# Log out (best effort), stop container, and wipe all persisted credentials/config/data.
clear-data:
	-@if [ -n "$$($(COMPOSE) ps -q $(SERVICE) 2>/dev/null)" ]; then \
		$(COMPOSE) exec -T $(SERVICE) /usr/local/bin/ws-cli logout >/dev/null 2>&1 || true; \
		$(COMPOSE) down; \
	fi
	@if [ -d data ]; then \
		find data -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || \
			docker run --rm -v "$(CURDIR)/data:/data" --entrypoint /bin/sh $(IMAGE) -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +' 2>/dev/null || \
			true; \
	fi
	@echo "Windscribe data cleared. Run 'make up' and 'make login' to sign in again."

# List Windscribe servers. Optional: TYPE=fav|static, FILTER=<pattern>
servers:
	@if [ -n "$(strip $(FILTER))" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli locations $(TYPE) | grep -i -- "$(FILTER)"; \
	else \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli locations $(TYPE); \
	fi

# List Windscribe servers with live ping latency (measured from host for direct RTT).
# Optional: TYPE=fav|static, FILTER=<pattern>, AVAILABLE=1, SORT=ping|name, COUNT=2, TIMEOUT=2
servers-ping:
	@python3 scripts/servers-ping.py \
		--conf "$(CURDIR)/data/.config/Windscribe/Windscribe2.conf" \
		--compose-cmd "$(COMPOSE)" \
		--service "$(SERVICE)" \
		$(if $(strip $(TYPE)),--type "$(strip $(TYPE))",) \
		$(if $(strip $(FILTER)),--filter "$(strip $(FILTER))",) \
		$(if $(filter 1 true TRUE yes YES on ON,$(strip $(AVAILABLE))),--available,) \
		--sort "$(SORT)" \
		--count "$(COUNT)" \
		--timeout "$(TIMEOUT)" \
		--workers "$(WORKERS)"

status:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli status

# Connect VPN. Examples:
#   make connect
#   make connect LOC=best
#   make connect LOC="New York" PROTO=wireguard:443
#   make connect STATIC="Dallas"
connect:
	@if [ -n "$(strip $(STATIC))" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli connect static "$(STATIC)"; \
	elif [ -n "$(strip $(LOC))" ] && [ -n "$(strip $(PROTO))" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli connect "$(LOC)" "$(PROTO)"; \
	elif [ -n "$(strip $(LOC))" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli connect "$(LOC)"; \
	elif [ -n "$(strip $(PROTO))" ]; then \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli connect "$(PROTO)"; \
	else \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli connect; \
	fi

disconnect:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli disconnect

firewall:
	@if [ -z "$(strip $(STATE))" ]; then \
		echo "Usage: make firewall STATE=on|off"; \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli status | grep -i '^Firewall:' || true; \
	else \
		$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli firewall "$(STATE)"; \
	fi

ports:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli ports $(or $(strip $(PROTO)),wireguard)

ip:
	@$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) curl -fsS --max-time 10 https://api.ipify.org; echo ""

ip-rotate:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli ip rotate

ip-fav:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli ip fav

ip-unfav:
	@test -n "$(strip $(IP))" || { echo "Usage: make ip-unfav IP=1.2.3.4"; exit 1; }
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli ip unfav "$(IP)"

amneziawg:
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli amneziawg

keylimit:
	@test -n "$(strip $(MODE))" || { echo "Usage: make keylimit MODE=keep|delete"; exit 1; }
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli keylimit "$(MODE)"

test-proxy:
	@mode=$$(printf '%s' "$(WINDSCRIBE_PROXY_MODE)" | tr '[:lower:]' '[:upper:]'); \
	if [ "$$mode" = "HTTP" ]; then \
		proxy_url="http://127.0.0.1:$(WINDSCRIBE_PROXY_PORT)"; \
	else \
		proxy_url="socks5h://127.0.0.1:$(WINDSCRIBE_PROXY_PORT)"; \
	fi; \
	echo "Testing proxy $$proxy_url..."; \
	curl -fsS --max-time 10 --proxy "$$proxy_url" https://api.ipify.org; echo ""

cli:
	@test -n "$(strip $(CMD))" || { echo "Usage: make cli CMD=\"status\""; exit 1; }
	$(COMPOSE) exec $(EXEC_TTY) $(SERVICE) /usr/local/bin/ws-cli $(CMD)

shell:
	$(COMPOSE) exec -it $(SERVICE) gosu $(USER) /bin/bash

help:
	@echo "docker-windscribe commands:"
	@echo "  Build & lifecycle:"
	@echo "    make build              Build $(IMAGE) (DEBIAN_VERSION=$(DEBIAN_VERSION), WINDSCRIBE_VERSION=$(WINDSCRIBE_VERSION))"
	@echo "    make build-no-cache     Rebuild ignoring Docker cache"
	@echo "    make clean              Remove $(IMAGE)"
	@echo "    make up / down / restart"
	@echo "    make logs / ps / config"
	@echo ""
	@echo "  Auth & data:"
	@echo "    make login              Interactive login (works with or without running container; supports CAPTCHA & 2FA)"
	@echo "    make logout             Log out (optional: FIREWALL=on)"
	@echo "    make clear-data         Log out, stop container, and wipe ./data credentials & config"
	@echo ""
	@echo "  VPN & proxy operations:"
	@echo "    make servers            List locations (optional: TYPE=fav|static, FILTER=US)"
	@echo "    make servers-ping       List all servers with live ping (FILTER=US, AVAILABLE=1, SORT=ping|name)"
	@echo "    make status             Show Windscribe status"
	@echo "    make connect            Connect (LOC=best|\"New York\", PROTO=wireguard:443, STATIC=Dallas)"
	@echo "    make disconnect         Disconnect VPN"
	@echo "    make firewall           Toggle firewall (STATE=on|off)"
	@echo "    make ports              List protocol ports (PROTO=wireguard|stealth|...)"
	@echo "    make ip                 Show external IP from inside container"
	@echo "    make ip-rotate / ip-fav / ip-unfav IP=..."
	@echo "    make amneziawg          List AmneziaWG censorship presets"
	@echo "    make keylimit           Set WireGuard key limit behavior (MODE=keep|delete)"
	@echo "    make test-proxy         Test exposed proxy (127.0.0.1:$(WINDSCRIBE_PROXY_PORT) $(WINDSCRIBE_PROXY_MODE))"
	@echo "    make cli CMD=\"...\"      Run arbitrary windscribe-cli subcommand"
	@echo "    make shell              Open shell in container (USER=wsuser|root)"
