# Built-in BuildKit frontend (Docker 23+) is used instead of `# syntax=docker/dockerfile:1`
# so builds work with DOCKER_REGISTRY mirrors without contacting registry-1.docker.io.
# ═══════════════════════════════════════════════════════════════════════════════
# WINDSCRIBE CLI - Fedora + Official Windscribe CLI-only .rpm + 3proxy
# ═══════════════════════════════════════════════════════════════════════════════
# Build settings and mirrors come from .env (see .env.example); empty mirrors = Docker Hub and official Fedora repos
ARG DOCKER_REGISTRY=
ARG FEDORA_VERSION=45
FROM ${DOCKER_REGISTRY:+${DOCKER_REGISTRY}/}fedora:${FEDORA_VERSION:-45}

ARG FEDORA_MIRROR=

ENV TERM=xterm-256color \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# ── Configure Fedora DNF mirror (when FEDORA_MIRROR is set) ──────────────────
RUN if [ -n "$FEDORA_MIRROR" ]; then \
      mirror="${FEDORA_MIRROR%/}"; \
      case "$mirror" in \
        http://*|https://*) ;; \
        *) mirror="https://$mirror" ;; \
      esac; \
      for dir in /etc/yum.repos.d /usr/share/dnf5/repos.d; do \
        for f in "$dir/fedora.repo" "$dir/fedora-updates.repo"; do \
          if [ -f "$f" ]; then \
            sed -i \
              -e 's/^metalink=/#metalink=/' \
              -e "s|^#baseurl=http://download\.example/pub/fedora/linux|baseurl=${mirror}|" \
              "$f"; \
          fi; \
        done; \
        rm -f "$dir/fedora-cisco-openh264.repo"; \
      done; \
    fi

# ── Install base system dependencies and 3proxy (BuildKit cache mounts) ──────
RUN --mount=type=cache,target=/var/cache/libdnf5,sharing=locked \
    --mount=type=cache,target=/var/cache/dnf,sharing=locked \
    dnf install -y --setopt=install_weak_deps=False --setopt=tsflags=nodocs --setopt=keepcache=1 \
      3proxy \
      ca-certificates \
      dbus-libs \
      dbus-tools \
      iproute \
      iptables-nft \
      nftables \
      openresolv \
      procps-ng \
      psmisc \
      shadow-utils \
      tzdata \
      util-linux

# ── Create runtime users/groups (before .rpm so windscribe gets 1000:1000) ───
# Startup runs as root for /dev/net/tun, PUID/PGID remapping, nftables kill switch,
# LAN routes, and /opt/windscribe/helper; the entrypoint drops privileges via setpriv
# to windscribe (PUID:PGID) for the Windscribe engine and proxy (65532:65532) for 3proxy.
RUN groupadd -g 1000 windscribe && \
    useradd -m -u 1000 -g 1000 -d /data -s /bin/bash windscribe && \
    groupadd --system -g 65532 proxy && \
    useradd --system -u 65532 -g 65532 -M -s /usr/sbin/nologin proxy

# ── Download, optionally verify, and install Windscribe CLI .rpm ─────────────
# Declared after base system layers so bumping WINDSCRIBE_VERSION preserves OS package cache.
ARG TARGETARCH
ARG WINDSCRIBE_VERSION=2.26.9
ARG WINDSCRIBE_ARCH=
ARG WINDSCRIBE_SHA256=

RUN --mount=type=cache,target=/var/cache/libdnf5,sharing=locked \
    --mount=type=cache,target=/var/cache/dnf,sharing=locked \
    ws_arch="${WINDSCRIBE_ARCH:-${TARGETARCH:-amd64}}" && \
    rpm_url="https://github.com/Windscribe/Desktop-App/releases/download/v${WINDSCRIBE_VERSION}/windscribe-cli_${WINDSCRIBE_VERSION}_${ws_arch}_fedora.rpm" && \
    echo "Downloading ${rpm_url}..." && \
    curl -fsSL -o /tmp/windscribe-cli.rpm "$rpm_url" && \
    if [ -n "$WINDSCRIBE_SHA256" ]; then \
      printf '%s  %s\n' "$WINDSCRIBE_SHA256" /tmp/windscribe-cli.rpm | sha256sum -c -; \
    fi && \
    dnf install -y --nogpgcheck --setopt=install_weak_deps=False --setopt=tsflags=nodocs --setopt=keepcache=1 /tmp/windscribe-cli.rpm && \
    rm -f /tmp/windscribe-cli.rpm && \
    ln -sf /opt/windscribe/windscribe-cli /usr/bin/windscribe-cli && \
    chgrp windscribe /opt/windscribe/Windscribe && \
    chmod 2755 /opt/windscribe/Windscribe && \
    mkdir -p /etc/windscribe && \
    if [ ! -f /etc/windscribe/platform ]; then \
      if [ "$(uname -m)" = "aarch64" ]; then \
        echo linux_rpm_arm64_cli > /etc/windscribe/platform; \
      else \
        echo linux_rpm_x64_cli > /etc/windscribe/platform; \
      fi; \
    fi && \
    test -x /usr/bin/3proxy && \
    test -x /usr/bin/windscribe-cli && \
    test -x /opt/windscribe/helper && \
    test -x /opt/windscribe/Windscribe

# ── Install runtime scripts ──────────────────────────────────────────────────
COPY --link --chmod=0644 scripts/lib/common.sh /usr/local/lib/docker-windscribe/common.sh
COPY --link --chmod=0755 scripts/windscribe-entrypoint.sh /usr/local/bin/windscribe-entrypoint
COPY --link --chmod=0755 scripts/windscribe-login.sh /usr/local/bin/windscribe-login
COPY --link --chmod=0755 scripts/windscribe-healthcheck.sh /usr/local/bin/windscribe-healthcheck
COPY --link --chmod=0755 scripts/windscribe-exec.sh /usr/local/bin/windscribe-exec

WORKDIR /data

EXPOSE 1080/tcp

LABEL org.opencontainers.image.title="docker-windscribe" \
      org.opencontainers.image.description="Headless Windscribe CLI v2 with 3proxy mixed proxy and nftables kill switch" \
      org.opencontainers.image.version="${WINDSCRIBE_VERSION}"

HEALTHCHECK --interval=30s --timeout=15s --retries=3 --start-period=45s \
  CMD ["/usr/local/bin/windscribe-healthcheck"]

ENTRYPOINT ["/usr/local/bin/windscribe-entrypoint"]
