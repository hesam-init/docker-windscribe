# Thin Make wrapper around scripts/windscribe.sh.
# Every target can also be run directly via `scripts/windscribe.sh --<command> [flags]`.
# Run `make help` or `scripts/windscribe.sh --help` for the full list of commands and options.

WINDSCRIBE_SH := $(CURDIR)/scripts/windscribe.sh

# Profile & service selectors (matching docker-vpn-socks conventions).
P ?=
S ?=
ifeq ($(origin SERVICE),command line)
TARGET_SVC := $(strip $(SERVICE))
else
TARGET_SVC := $(strip $(S))
endif

COMMON_FLAGS := $(if $(strip $(P)),--profile "$(strip $(P))",) \
                $(if $(TARGET_SVC),--service "$(TARGET_SVC)",)

# Optional arguments for CLI targets
ARGS ?=
LOC ?=
PROTO ?=
STATIC ?=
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

CONNECT_PROTO_FLAG := $(if $(filter command line,$(origin PROTO)),--proto "$(strip $(PROTO))",$(if $(strip $(PROTO)),--proto "$(strip $(PROTO))",))

.PHONY: all build build-no-cache clean up stop down restart logs ps config profiles \
        login logout clear-data servers servers-ping status connect disconnect \
        firewall protocols ports ip ip-rotate ip-fav ip-unfav amneziawg keylimit \
        test-proxy test-gost cli shell help

all: build

build:
	@$(WINDSCRIBE_SH) --build $(if $(strip $(ARGS)),--args "$(ARGS)",)

build-no-cache:
	@$(WINDSCRIBE_SH) --build-no-cache $(if $(strip $(ARGS)),--args "$(ARGS)",)

clean:
	@$(WINDSCRIBE_SH) --clean

up:
	@$(WINDSCRIBE_SH) --up $(COMMON_FLAGS)

stop:
	@$(WINDSCRIBE_SH) --stop $(COMMON_FLAGS)

down:
	@$(WINDSCRIBE_SH) --down $(COMMON_FLAGS)

restart:
	@$(WINDSCRIBE_SH) --restart $(COMMON_FLAGS)

logs:
	@$(WINDSCRIBE_SH) --logs $(COMMON_FLAGS)

ps:
	@$(WINDSCRIBE_SH) --ps $(COMMON_FLAGS)

config:
	@$(WINDSCRIBE_SH) --config $(COMMON_FLAGS)

profiles:
	@$(WINDSCRIBE_SH) --profiles

login:
	@$(WINDSCRIBE_SH) --login

logout:
	@$(WINDSCRIBE_SH) --logout $(COMMON_FLAGS) $(if $(strip $(FIREWALL)),--firewall "$(strip $(FIREWALL))",)

clear-data:
	@$(WINDSCRIBE_SH) --clear-data

servers:
	@$(WINDSCRIBE_SH) --servers $(COMMON_FLAGS) \
		$(if $(strip $(TYPE)),--type "$(strip $(TYPE))",) \
		$(if $(strip $(PRO)),--pro "$(strip $(PRO))",) \
		$(if $(strip $(FILTER)),--filter "$(strip $(FILTER))",)

servers-ping:
	@$(WINDSCRIBE_SH) --servers-ping $(COMMON_FLAGS) \
		$(if $(strip $(TYPE)),--type "$(strip $(TYPE))",) \
		$(if $(strip $(PRO)),--pro "$(strip $(PRO))",) \
		$(if $(strip $(FILTER)),--filter "$(strip $(FILTER))",) \
		$(if $(strip $(AVAILABLE)),--available "$(strip $(AVAILABLE))",) \
		--sort "$(SORT)" --count "$(COUNT)" --timeout "$(TIMEOUT)" --workers "$(WORKERS)"

status:
	@$(WINDSCRIBE_SH) --status $(COMMON_FLAGS)

connect:
	@$(WINDSCRIBE_SH) --connect $(COMMON_FLAGS) \
		$(if $(strip $(STATIC)),--static "$(strip $(STATIC))",) \
		$(if $(strip $(LOC)),--loc "$(strip $(LOC))",) \
		$(CONNECT_PROTO_FLAG)

disconnect:
	@$(WINDSCRIBE_SH) --disconnect $(COMMON_FLAGS)

firewall:
	@$(WINDSCRIBE_SH) --firewall $(COMMON_FLAGS) $(if $(strip $(STATE)),--state "$(strip $(STATE))",)

protocols:
	@$(WINDSCRIBE_SH) --protocols $(COMMON_FLAGS)

ports:
	@$(WINDSCRIBE_SH) --ports $(COMMON_FLAGS) $(if $(strip $(PROTO)),--proto "$(strip $(PROTO))",)

ip:
	@$(WINDSCRIBE_SH) --ip $(COMMON_FLAGS)

ip-rotate:
	@$(WINDSCRIBE_SH) --ip-rotate $(COMMON_FLAGS)

ip-fav:
	@$(WINDSCRIBE_SH) --ip-fav $(COMMON_FLAGS)

ip-unfav:
	@$(WINDSCRIBE_SH) --ip-unfav $(COMMON_FLAGS) $(if $(strip $(IP)),--ip-addr "$(strip $(IP))",)

amneziawg:
	@$(WINDSCRIBE_SH) --amneziawg $(COMMON_FLAGS)

keylimit:
	@$(WINDSCRIBE_SH) --keylimit $(COMMON_FLAGS) $(if $(strip $(MODE)),--mode "$(strip $(MODE))",)

test-proxy:
	@$(WINDSCRIBE_SH) --test-proxy $(COMMON_FLAGS) --host "$(HOST)"

test-gost:
	@$(WINDSCRIBE_SH) --test-gost --host "$(HOST)"

cli:
	@$(WINDSCRIBE_SH) --cli $(COMMON_FLAGS) $(if $(strip $(CMD)),--cmd "$(CMD)",)

shell:
	@$(WINDSCRIBE_SH) --shell $(COMMON_FLAGS) --user "$(SHELL_USER)"

help:
	@echo "docker-windscribe commands (also available directly via scripts/windscribe.sh --<command>):"
	@echo "  Profile & service selectors:"
	@echo "    P=<profiles>            Comma- or space-separated profiles (default: default; e.g. P=multi, P=\"ch de\", P=default)"
	@echo "    S=<service>             Target a specific service (e.g. S=windscribe-ch, S=windscribe)"
	@echo ""
	@echo "  Build & lifecycle:"
	@echo "    make build              Build windscribe-cli:latest using .env mirrors & version"
	@echo "    make build-no-cache     Rebuild ignoring Docker cache"
	@echo "    make clean              Remove windscribe-cli:latest"
	@echo "    make up / stop / down / restart  [P=...] [S=...]"
	@echo "    make logs / ps / config / profiles  [P=...] [S=...]"
	@echo ""
	@echo "  Auth & data (shared across all profiles via ./data):"
	@echo "    make login              Interactive login into shared ./data (supports CAPTCHA & 2FA)"
	@echo "    make logout             Log out (optional: FIREWALL=on, S=<service>)"
	@echo "    make clear-data         Log out, stop all profiles, and wipe ./data credentials & config"
	@echo ""
	@echo "  VPN & proxy operations:"
	@echo "    make servers            List locations (TYPE=fav|static, PRO=true|false, FILTER=US)"
	@echo "    make servers-ping       List servers with live ping (PRO=true|false, FILTER=US, AVAILABLE=true, SORT=ping|name)"
	@echo "    make status             Show status for all running Windscribe containers (or S=<service>)"
	@echo "    make connect            Connect (LOC=best|\"New York\", PROTO=udp:54783 [default: WINDSCRIBE_PROTOCOL], STATIC=Dallas, S=<service>)"
	@echo "    make disconnect         Disconnect VPN [S=<service>]"
	@echo "    make firewall           Toggle firewall (STATE=on|off, S=<service>)"
	@echo "    make protocols          List all supported VPN protocols and their available ports"
	@echo "    make ports              List protocol ports (PROTO=wireguard|stealth|...)"
	@echo "    make ip                 Show external IP for all running Windscribe containers (or S=<service>)"
	@echo "    make ip-rotate / ip-fav / ip-unfav IP=...  [S=<service>]"
	@echo "    make amneziawg          List AmneziaWG censorship presets"
	@echo "    make keylimit           Set WireGuard key limit behavior (MODE=keep|delete, S=<service>)"
	@echo "    make test-proxy         Test exposed built-in proxy for all running Windscribe containers (HOST=127.0.0.1, S=<service>)"
	@echo "    make test-gost          Test GOST auto proxy (HOST=127.0.0.1)"
	@echo "    make cli CMD=\"...\"      Run arbitrary windscribe-cli subcommand [S=<service>]"
	@echo "    make shell              Open shell in container (SHELL_USER=windscribe|root, S=<service>)"
	@echo ""
	@echo "  Direct script usage: scripts/windscribe.sh --help"
