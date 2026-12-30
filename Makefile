# Builds the Windscribe CLI image with BuildKit (`DOCKER_BUILDKIT=1 docker build`) and manages
# multi-profile proxy containers (ports 1080-1085) sharing a single logged-in session in ./data/windscribe
# with per-service state (WireGuard keypairs) and logs in ./data/instances/<service>/{state,logs}.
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
WINDSCRIBE_VERSION    ?= $(or $(strip $(call env_val,WINDSCRIBE_VERSION)),2.25.8)
WINDSCRIBE_ARCH       ?= $(strip $(call env_val,WINDSCRIBE_ARCH))
WINDSCRIBE_SHA256     ?= $(strip $(call env_val,WINDSCRIBE_SHA256))
WINDSCRIBE_PROTOCOL   ?= $(strip $(call env_val,WINDSCRIBE_PROTOCOL))
COMPOSE_PROFILES      ?= $(strip $(call env_val,COMPOSE_PROFILES))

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
EXEC_TTY := $(shell [ -t 0 ] && echo "" || echo "-T")

# Multi-profile selection (mirrors docker-vpn-socks):
#   P=...  comma- or space-separated profiles, e.g. `make up P="default de"` or `make up P=eu`
#   S=...  specific service(s), e.g. `make status S=windscribe-de` or `make shell S=windscribe-default`
P ?=
S ?=
SERVICE ?=
TARGET_S := $(or $(strip $(S)),$(strip $(SERVICE)))
DEFAULT_PROFILE ?= default
COMMA := ,

# Explicit --profile flags override .env COMPOSE_PROFILES; when P and S are unset,
# `up`/`restart` respect COMPOSE_PROFILES if set in .env and otherwise fall back to DEFAULT_PROFILE.
PROFILE_FLAGS = $(if $(strip $(P)),$(foreach p,$(subst $(COMMA), ,$(P)),--profile $(p)))
UP_PROFILE_FLAGS = $(if $(strip $(P)),$(PROFILE_FLAGS),$(if $(strip $(TARGET_S)),--profile all,$(if $(strip $(COMPOSE_PROFILES)),,--profile $(DEFAULT_PROFILE))))
ALL_PROFILE_FLAGS = $(if $(strip $(P)),$(PROFILE_FLAGS),--profile all)

WINDSCRIBE_DIR := $(CURDIR)/data/windscribe
INSTANCES_DIR := $(CURDIR)/data/instances
STANDALONE_RUN = { docker image inspect $(IMAGE) >/dev/null 2>&1 || { echo "Image $(IMAGE) not found. Run 'make build' first." >&2; exit 1; }; } && mkdir -p "$(WINDSCRIBE_DIR)" && docker run --rm -v "$(WINDSCRIBE_DIR):/auth:ro" --entrypoint /usr/local/bin/windscribe-exec $(IMAGE) --standalone

# Optional arguments for CLI targets
LOC ?=
PROTO ?=
STATIC ?=
ifeq ($(origin PROTO),command line)
CONNECT_PROTO := $(strip $(PROTO))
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

# Shared shell snippets for resolving running target service(s).
# 1) Fleet commands (status, ip, test-proxy): target S= if set, else running services in P= or all.
define RESOLVE_FLEET_SVCS
svcs="$(strip $(TARGET_S))"; \
if [ -z "$$svcs" ]; then \
	svcs=$$($(COMPOSE) $(ALL_PROFILE_FLAGS) ps --services --filter status=running 2>/dev/null || true); \
fi; \
if [ -z "$$svcs" ]; then \
	echo "No running Windscribe containers found. Start one with 'make up' or 'make up P=...'." >&2; \
	exit 1; \
fi
endef

# 2) Targeted single-container commands (connect, disconnect, firewall, shell, cli, etc.):
#    use S= if set; else auto-target if exactly 1 container is running; else prompt for S=.
define RESOLVE_SINGLE_SVC
svc="$(strip $(TARGET_S))"; \
if [ -n "$$svc" ]; then \
	set -- $$svc; \
	if [ $$# -ne 1 ]; then \
		echo "This command targets a single service; specify one via S=<service> (got: $$svc)." >&2; \
		exit 1; \
	fi; \
	svc="$$1"; \
else \
	running=$$($(COMPOSE) $(ALL_PROFILE_FLAGS) ps --services --filter status=running 2>/dev/null || true); \
	set -- $$running; \
	if [ $$# -eq 0 ]; then \
		echo "No running Windscribe containers found. Start one with 'make up' or 'make up P=...'." >&2; \
		exit 1; \
	elif [ $$# -eq 1 ]; then \
		svc="$$1"; \
	else \
		echo "Multiple Windscribe containers are running ($$*). Specify one with S=<service> (e.g. 'make $@ S=$$1')." >&2; \
		exit 1; \
	fi; \
fi
endef

# 3) Account/global query commands (servers, protocols, ports, amneziawg):
#    use S= if set, otherwise pick the first running container, or leave svc empty
#    so callers fall back to a one-shot standalone container reading ./data/windscribe read-only.
define RESOLVE_ANY_SVC
svc="$(strip $(TARGET_S))"; \
if [ -n "$$svc" ]; then \
	set -- $$svc; \
	svc="$$1"; \
else \
	svc=$$($(COMPOSE) $(ALL_PROFILE_FLAGS) ps --services --filter status=running 2>/dev/null | head -n 1); \
fi
endef

.PHONY: all build build-no-cache clean up down restart logs ps config config-print profiles \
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
	@mkdir -p "$(WINDSCRIBE_DIR)" "$(INSTANCES_DIR)"; \
	svcs="$(strip $(TARGET_S))"; \
	if [ -z "$$svcs" ]; then \
		svcs=$$($(COMPOSE) $(UP_PROFILE_FLAGS) config --services); \
	fi; \
	for svc in $$svcs; do \
		mkdir -p "$(INSTANCES_DIR)/$$svc/state" "$(INSTANCES_DIR)/$$svc/logs"; \
	done
	$(COMPOSE) $(UP_PROFILE_FLAGS) up -d $(TARGET_S)

# `make down` stops all profiles; `make down P=de` stops only profile `de`;
# `make down S=windscribe-de` stops and removes only `windscribe-de` without touching other running proxies.
down:
	@if [ -n "$(strip $(TARGET_S))" ]; then \
		$(COMPOSE) $(ALL_PROFILE_FLAGS) rm -sf $(TARGET_S); \
	elif [ -n "$(strip $(P))" ]; then \
		svcs=$$($(COMPOSE) $(PROFILE_FLAGS) config --services); \
		if [ -n "$$svcs" ]; then \
			$(COMPOSE) $(PROFILE_FLAGS) rm -sf $$svcs; \
		fi; \
	else \
		$(COMPOSE) --profile all down; \
	fi

restart:
	$(COMPOSE) $(ALL_PROFILE_FLAGS) restart $(TARGET_S)

logs:
	$(COMPOSE) $(ALL_PROFILE_FLAGS) logs -f $(TARGET_S)

ps:
	$(COMPOSE) $(ALL_PROFILE_FLAGS) ps $(TARGET_S)

config:
	$(COMPOSE) $(ALL_PROFILE_FLAGS) --profile auth config --quiet && echo "Compose configuration is valid."

config-print:
	$(COMPOSE) $(ALL_PROFILE_FLAGS) config

profiles:
	@$(COMPOSE) config --profiles 2>/dev/null || awk '/^[[:space:]]*profiles:/ { in_p=1; sub(/^[[:space:]]*profiles:[[:space:]]*/, ""); if ($$0 ~ /^\[/) { gsub(/[][ "]/, ""); n=split($$0,a,","); for(i=1;i<=n;i++) if(a[i]!="") print a[i]; in_p=0 } next } in_p && /^[[:space:]]*-[[:space:]]+/ { sub(/^[[:space:]]*-[[:space:]]+/, ""); gsub(/[" ]/, ""); if($$0!="") print $$0; next } in_p { in_p=0 }' compose.yaml | sort -u

# Interactive shared login into ./data/windscribe (one-shot container, never binds proxy ports).
# Uses WINDSCRIBE_USERNAME / WINDSCRIBE_PASSWORD from .env if set, prompts otherwise,
# and renders ASCII CAPTCHA / 2FA prompts in the terminal.
login:
	@mkdir -p "$(WINDSCRIBE_DIR)" "$(INSTANCES_DIR)/windscribe-auth/logs"
	$(COMPOSE) --profile auth run --rm $(EXEC_TTY) --entrypoint /usr/local/bin/windscribe-login windscribe-auth --standalone
	@running=$$($(COMPOSE) --profile all ps --services --filter status=running 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$$//'); \
	if [ -n "$$running" ]; then \
		echo "Note: running proxy container(s) ($$running) will pick up the updated session after 'make restart'."; \
	fi

# Stop all running proxies and revoke the shared session in ./data/windscribe.
# Pass FIREWALL=on to keep the firewall enabled in auth config after logout.
logout:
	@mkdir -p "$(WINDSCRIBE_DIR)" "$(INSTANCES_DIR)/windscribe-auth/logs"
	@running=$$($(COMPOSE) --profile all ps --services --filter status=running 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$$//'); \
	if [ -n "$$running" ]; then \
		echo "Stopping running proxy container(s) ($$running) before revoking shared session..."; \
		$(COMPOSE) --profile all down; \
	fi
	$(COMPOSE) --profile auth run --rm $(EXEC_TTY) --entrypoint /usr/local/bin/windscribe-logout windscribe-auth --standalone $(FIREWALL)

# Wipe persisted data:
# - With S=<service>: stops/removes that container and clears ./data/instances/<service>/{state,logs} (preserves ./data/windscribe).
# - Without S=: stops all containers, logs out ./data/windscribe (best effort), and clears ./data/windscribe + ./data/instances.
clear-data:
	@if [ -n "$(strip $(TARGET_S))" ]; then \
		$(COMPOSE) --profile all rm -sf $(TARGET_S) >/dev/null 2>&1 || true; \
		for svc in $(TARGET_S); do \
			dir="$(INSTANCES_DIR)/$$svc"; \
			if [ -d "$$dir" ]; then \
				find "$$dir" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || \
					docker run --rm -v "$$dir:/data" --entrypoint /bin/sh $(IMAGE) -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +' 2>/dev/null || \
					true; \
			fi; \
		done; \
		echo "Cleared persisted state and logs for: $(TARGET_S) (shared ./data/windscribe preserved)."; \
	else \
		$(COMPOSE) --profile all down >/dev/null 2>&1 || true; \
		if [ -f "$(WINDSCRIBE_DIR)/.config/Windscribe/Windscribe2.conf" ]; then \
			mkdir -p "$(INSTANCES_DIR)/windscribe-auth/logs"; \
			$(COMPOSE) --profile auth run --rm -T --entrypoint /usr/local/bin/windscribe-logout windscribe-auth --standalone >/dev/null 2>&1 || true; \
		fi; \
		if [ -d "$(CURDIR)/data" ]; then \
			find "$(CURDIR)/data" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || \
				docker run --rm -v "$(CURDIR)/data:/data" --entrypoint /bin/sh $(IMAGE) -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +' 2>/dev/null || \
				true; \
		fi; \
		mkdir -p "$(WINDSCRIBE_DIR)" "$(INSTANCES_DIR)"; \
		echo "All Windscribe auth, state, and log data cleared. Run 'make login' and 'make up' to sign in again."; \
	fi

# List Windscribe servers. Optional: TYPE=fav|static, PRO=true|false, FILTER=<pattern>, S=<service>
servers:
	@$(RESOLVE_ANY_SVC); \
	pro=$$(printf '%s' "$(strip $(PRO))" | tr '[:upper:]' '[:lower:]'); \
	case "$$pro" in \
		""|all) pro="all" ;; \
		yes|true|1|on|only) pro="only" ;; \
		no|false|0|off|free|none) pro="no" ;; \
		*) echo "Invalid PRO='$(strip $(PRO))' (expected true|false|all)" >&2; exit 1 ;; \
	esac; \
	if [ -n "$$svc" ]; then \
		out=$$($(COMPOSE) --profile all exec -T "$$svc" /usr/local/bin/windscribe-exec locations $(TYPE)) || exit $$?; \
	else \
		out=$$($(STANDALONE_RUN) locations $(TYPE)) || exit $$?; \
	fi; \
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
# Optional: TYPE=fav|static, PRO=true|false, FILTER=<pattern>, AVAILABLE=true, SORT=ping|name, COUNT=2, TIMEOUT=2, S=<service>
servers-ping:
	@avail=$$(printf '%s' "$(strip $(AVAILABLE))" | tr '[:upper:]' '[:lower:]'); \
	avail_flag=""; \
	case "$$avail" in \
		""|false|0|no|off) ;; \
		true|1|yes|on) avail_flag="--available" ;; \
		*) echo "Invalid AVAILABLE='$(strip $(AVAILABLE))' (expected true|false)" >&2; exit 1 ;; \
	esac; \
	svc="$(strip $(TARGET_S))"; \
	if [ -n "$$svc" ]; then \
		set -- $$svc; \
		svc="$$1"; \
	else \
		svc=$$($(COMPOSE) $(ALL_PROFILE_FLAGS) ps --services --filter status=running 2>/dev/null | head -n 1); \
	fi; \
	conf="$(WINDSCRIBE_DIR)/.config/Windscribe/Windscribe2.conf"; \
	if [ -n "$$svc" ]; then \
		python3 scripts/windscribe-servers-ping.py \
			--conf "$$conf" \
			--compose-cmd "$(COMPOSE) --profile all" \
			--service "$$svc" \
			$(if $(strip $(TYPE)),--type "$(strip $(TYPE))",) \
			$(if $(strip $(PRO)),--pro "$(strip $(PRO))",) \
			$(if $(strip $(FILTER)),--filter "$(strip $(FILTER))",) \
			$$avail_flag \
			--sort "$(SORT)" \
			--count "$(COUNT)" \
			--timeout "$(TIMEOUT)" \
			--workers "$(WORKERS)"; \
	else \
		python3 scripts/windscribe-servers-ping.py \
			--conf "$$conf" \
			$(if $(strip $(TYPE)),--type "$(strip $(TYPE))",) \
			$(if $(strip $(PRO)),--pro "$(strip $(PRO))",) \
			$(if $(strip $(FILTER)),--filter "$(strip $(FILTER))",) \
			$$avail_flag \
			--sort "$(SORT)" \
			--count "$(COUNT)" \
			--timeout "$(TIMEOUT)" \
			--workers "$(WORKERS)"; \
	fi

# Fleet command: shows status for all running services (or filtered by P=/S=).
status:
	@$(RESOLVE_FLEET_SVCS); \
	rc=0; \
	for svc in $$svcs; do \
		port=$$($(COMPOSE) --profile all port "$$svc" 1080 2>/dev/null | head -n 1 | awk -F: '{print $$NF}'); \
		printf '=== %s%s ===\n' "$$svc" "$${port:+ (port $$port)}"; \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec status || rc=1; \
		echo ""; \
	done; \
	exit $$rc

# Connect VPN on a single target service (S=<service> when multiple are running).
# Defaults protocol to WINDSCRIBE_PROTOCOL from .env unless PROTO= is passed.
connect:
	@$(RESOLVE_SINGLE_SVC); \
	if [ -n "$(strip $(STATIC))" ] && [ -n "$(CONNECT_PROTO)" ]; then \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec connect static "$(STATIC)" "$(CONNECT_PROTO)"; \
	elif [ -n "$(strip $(STATIC))" ]; then \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec connect static "$(STATIC)"; \
	elif [ -n "$(strip $(LOC))" ] && [ -n "$(CONNECT_PROTO)" ]; then \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec connect "$(LOC)" "$(CONNECT_PROTO)"; \
	elif [ -n "$(strip $(LOC))" ]; then \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec connect "$(LOC)"; \
	elif [ -n "$(CONNECT_PROTO)" ]; then \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec connect "$(CONNECT_PROTO)"; \
	else \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec connect; \
	fi

disconnect:
	@$(RESOLVE_SINGLE_SVC); \
	$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec disconnect

firewall:
	@$(RESOLVE_SINGLE_SVC); \
	if [ -z "$(strip $(STATE))" ]; then \
		echo "Usage: make firewall [S=<service>] STATE=on|off"; \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec status | grep -i '^Firewall:' || true; \
	else \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec firewall "$(STATE)"; \
	fi

# List all supported VPN protocols and their available ports.
protocols:
	@$(RESOLVE_ANY_SVC); \
	script='protos=$$(/usr/local/bin/windscribe-exec ports --help 2>/dev/null | sed -n "s/^[[:space:]]*protocol[[:space:]]\+//p" | head -n 1 | tr "," " "); '\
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
	'done'; \
	if [ -n "$$svc" ]; then \
		$(COMPOSE) --profile all exec -T "$$svc" sh -c "$$script"; \
	else \
		$(STANDALONE_RUN) --sh "$$script"; \
	fi

ports:
	@$(RESOLVE_ANY_SVC); \
	if [ -n "$$svc" ]; then \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec ports $(or $(strip $(PROTO)),wireguard); \
	else \
		$(STANDALONE_RUN) ports $(or $(strip $(PROTO)),wireguard); \
	fi

# Fleet command: shows external IP from inside all running services (or filtered by P=/S=).
ip:
	@$(RESOLVE_FLEET_SVCS); \
	rc=0; \
	for svc in $$svcs; do \
		port=$$($(COMPOSE) --profile all port "$$svc" 1080 2>/dev/null | head -n 1 | awk -F: '{print $$NF}'); \
		ip_out=$$($(COMPOSE) --profile all exec -T "$$svc" curl -fsS --max-time 10 https://api.ipify.org 2>&1) || { \
			printf '%-14s (port %-4s): ERROR (%s)\n' "$$svc" "$${port:-?}" "$$ip_out" >&2; \
			rc=1; \
			continue; \
		}; \
		printf '%-14s (port %-4s): %s\n' "$$svc" "$${port:-?}" "$$ip_out"; \
	done; \
	exit $$rc

ip-rotate:
	@$(RESOLVE_SINGLE_SVC); \
	$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec ip rotate

ip-fav:
	@$(RESOLVE_SINGLE_SVC); \
	$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec ip fav

ip-unfav:
	@test -n "$(strip $(IP))" || { echo "Usage: make ip-unfav [S=<service>] IP=1.2.3.4"; exit 1; }
	@$(RESOLVE_SINGLE_SVC); \
	$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec ip unfav "$(IP)"

amneziawg:
	@$(RESOLVE_ANY_SVC); \
	if [ -n "$$svc" ]; then \
		$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec amneziawg; \
	else \
		$(STANDALONE_RUN) amneziawg; \
	fi

keylimit:
	@test -n "$(strip $(MODE))" || { echo "Usage: make keylimit [S=<service>] MODE=keep|delete"; exit 1; }
	@$(RESOLVE_SINGLE_SVC); \
	$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec keylimit "$(MODE)"

# Fleet command: tests HTTP & SOCKS5 3proxy endpoints for all running services (or filtered by P=/S=).
test-proxy:
	@$(RESOLVE_FLEET_SVCS); \
	rc=0; \
	for svc in $$svcs; do \
		port=$$($(COMPOSE) --profile all port "$$svc" 1080 2>/dev/null | head -n 1 | awk -F: '{print $$NF}'); \
		if [ -z "$$port" ]; then \
			echo "=== $$svc: no published port for 1080/tcp ===" >&2; \
			rc=1; \
			continue; \
		fi; \
		echo "=== $$svc ($(HOST):$$port) ==="; \
		printf '  HTTP   (http://%s:%s):   ' "$(HOST)" "$$port"; \
		curl -fsS --max-time 10 --proxy "http://$(HOST):$$port" https://api.ipify.org && echo "" || { echo "FAILED"; rc=1; }; \
		printf '  SOCKS5 (socks5h://%s:%s): ' "$(HOST)" "$$port"; \
		curl -fsS --max-time 10 --proxy "socks5h://$(HOST):$$port" https://api.ipify.org && echo "" || { echo "FAILED"; rc=1; }; \
	done; \
	exit $$rc

cli:
	@test -n "$(strip $(CMD))" || { echo "Usage: make cli [S=<service>] CMD=\"status\""; exit 1; }
	@$(RESOLVE_SINGLE_SVC); \
	$(COMPOSE) --profile all exec $(EXEC_TTY) "$$svc" /usr/local/bin/windscribe-exec $(CMD)

shell:
	@$(RESOLVE_SINGLE_SVC); \
	$(COMPOSE) --profile all exec $(EXEC_TTY) -u $(SHELL_USER) "$$svc" /bin/bash

help:
	@echo "docker-windscribe commands (multi-profile ports 1080-1085, shared auth in ./data/windscribe, per-service state/logs in ./data/instances/<service>/{state,logs}):"
	@echo "  Profile & service selectors:"
	@echo "    P=...                   Profile(s), e.g. P=default, P=de, P=\"default de nl\", P=eu, P=us, P=all (default: $(DEFAULT_PROFILE) or COMPOSE_PROFILES)"
	@echo "    S=...                   Specific service(s): windscribe-default (1080), windscribe-de (1081), windscribe-nl (1082), windscribe-uk (1083), windscribe-fr (1084), windscribe-us (1085)"
	@echo ""
	@echo "  Build & lifecycle:"
	@echo "    make build              Build $(IMAGE) (FEDORA_VERSION=$(FEDORA_VERSION), WINDSCRIBE_VERSION=$(WINDSCRIBE_VERSION))"
	@echo "    make build-no-cache     Rebuild ignoring Docker cache"
	@echo "    make clean              Remove $(IMAGE)"
	@echo "    make up [P=...] [S=...] Start selected profile(s) (default: $(DEFAULT_PROFILE) / port 1080 only)"
	@echo "    make down [P=...] [S=...] Stop all profiles, or only the selected P=/S="
	@echo "    make restart [P=...] [S=...] Restart selected profile(s)/service(s)"
	@echo "    make logs [P=...] [S=...] Follow container logs (all profiles when P is empty)"
	@echo "    make ps [P=...] [S=...] List containers (all profiles when P is empty)"
	@echo "    make config             Validate compose.yaml quietly (safe, no credential output)"
	@echo "    make config-print [P=...] Print the resolved proxy compose config"
	@echo "    make profiles           List available profiles"
	@echo ""
	@echo "  Shared auth & data:"
	@echo "    make login              Interactive shared login saved once into ./data/windscribe (supports CAPTCHA & 2FA)"
	@echo "    make logout             Stop running proxies and revoke the shared session in ./data/windscribe (optional: FIREWALL=on)"
	@echo "    make clear-data [S=...] Wipe all auth/instances, or only ./data/instances/<S> when S= is set"
	@echo ""
	@echo "  Fleet checks (run across all running services, or filter with P=/S=):"
	@echo "    make status             Show Windscribe status per running service"
	@echo "    make ip                 Show external IP per running service"
	@echo "    make test-proxy         Test HTTP & SOCKS5 3proxy endpoints (HOST=127.0.0.1) per running service"
	@echo ""
	@echo "  Query operations (work with or without running containers; pass S=<service> to target one):"
	@echo "    make servers            List locations (TYPE=fav|static, PRO=true|false, FILTER=US)"
	@echo "    make servers-ping       List servers with live ping (PRO=true|false, FILTER=US, AVAILABLE=true, SORT=ping|name)"
	@echo "    make protocols / ports  List supported protocols / ports (PROTO=wireguard|stealth|...)"
	@echo "    make amneziawg          List AmneziaWG censorship presets"
	@echo ""
	@echo "  Targeted container operations (pass S=<service> when multiple proxies are running):"
	@echo "    make connect            Connect (S=windscribe-de, LOC=best|\"New York\", PROTO=udp:54783, STATIC=Dallas)"
	@echo "    make disconnect         Disconnect VPN (S=windscribe-de)"
	@echo "    make firewall           Toggle firewall (S=windscribe-de, STATE=on|off)"
	@echo "    make ip-rotate / ip-fav / ip-unfav IP=..."
	@echo "    make keylimit           Set WireGuard key limit behavior (MODE=keep|delete)"
	@echo "    make cli CMD=\"...\"      Run arbitrary windscribe-cli subcommand (S=windscribe-de)"
	@echo "    make shell              Open shell in container (S=windscribe-de, SHELL_USER=windscribe|root)"
