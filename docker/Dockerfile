# ═══════════════════════════════════════════════════════════════════════════════
# WINDSCRIBE CLI - Debian Trixie + Official Windscribe CLI-only .deb
# ═══════════════════════════════════════════════════════════════════════════════
# Build settings and mirrors come from .env (see .env.example); empty mirrors = Docker Hub and official Debian repos
ARG DOCKER_REGISTRY=
ARG DEBIAN_VERSION=trixie-slim
FROM ${DOCKER_REGISTRY:+${DOCKER_REGISTRY}/}debian:${DEBIAN_VERSION:-trixie-slim}

ARG APT_REGISTRY=
ARG WINDSCRIBE_VERSION=2.25.8
ARG WINDSCRIBE_ARCH=amd64

ENV DEBIAN_FRONTEND=noninteractive \
    TERM=xterm-256color \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# ── Mirror setup (only when APT_REGISTRY is set, else keep official Debian repos) ──
RUN if [ -n "$APT_REGISTRY" ]; then \
      mirror="${APT_REGISTRY%/}"; \
      case "$mirror" in \
        http://*|https://*) ;; \
        *) mirror="http://$mirror" ;; \
      esac; \
      for f in /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list; do \
        if [ -f "$f" ]; then \
          sed -i \
            -e "s|https\?://deb\.debian\.org/debian-security|${mirror}-security|g" \
            -e "s|https\?://security\.debian\.org/debian-security|${mirror}-security|g" \
            -e "s|https\?://deb\.debian\.org/debian|${mirror}|g" \
            "$f"; \
        fi; \
      done; \
    fi

# ── Install base system dependencies ─────────────────────────────────────────
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      dbus \
      gosu \
      iproute2 \
      iptables \
      nftables \
      openresolv \
      procps \
      psmisc \
      tzdata \
    && rm -rf /var/lib/apt/lists/*

# ── Non-root runtime user (created before .deb so wsuser cleanly gets 1000:1000) ──
RUN groupadd -g 1000 wsuser && \
    useradd -m -u 1000 -g 1000 -d /data -s /bin/bash wsuser

# ── Download and install Windscribe CLI .deb from GitHub releases ────────────
RUN deb_url="https://github.com/Windscribe/Desktop-App/releases/download/v${WINDSCRIBE_VERSION}/windscribe-cli_${WINDSCRIBE_VERSION}_${WINDSCRIBE_ARCH}.deb" && \
    echo "Downloading ${deb_url}..." && \
    curl -fsSL -o /tmp/windscribe-cli.deb "$deb_url" && \
    apt-get update && \
    apt-get install -y --no-install-recommends /tmp/windscribe-cli.deb && \
    getent group windscribe >/dev/null 2>&1 || groupadd windscribe && \
    id -u windscribe >/dev/null 2>&1 || useradd -r -g windscribe -s /bin/false windscribe && \
    usermod -aG windscribe wsuser && \
    ln -sf /opt/windscribe/windscribe-cli /usr/bin/windscribe-cli && \
    chgrp windscribe /opt/windscribe/Windscribe && \
    chmod 2755 /opt/windscribe/Windscribe && \
    mkdir -p /etc/windscribe && \
    if [ ! -f /etc/windscribe/platform ]; then \
      if [ "$(uname -m)" = "aarch64" ]; then \
        echo linux_deb_arm64_cli > /etc/windscribe/platform; \
      else \
        echo linux_deb_x64_cli > /etc/windscribe/platform; \
      fi; \
    fi && \
    test -x /usr/bin/windscribe-cli && \
    test -x /opt/windscribe/helper && \
    test -x /opt/windscribe/Windscribe && \
    rm -rf /tmp/windscribe-cli.deb /var/lib/apt/lists/* /tmp/* /var/tmp/*

# ── Runtime scripts ──────────────────────────────────────────────────────────
COPY scripts/lib/common.sh /usr/local/lib/docker-windscribe/common.sh
COPY scripts/entrypoint.sh scripts/login.sh scripts/healthcheck.sh /usr/local/bin/
COPY scripts/windscribe-exec.sh /usr/local/bin/ws-cli
RUN chmod +x \
      /usr/local/bin/entrypoint.sh \
      /usr/local/bin/login.sh \
      /usr/local/bin/healthcheck.sh \
      /usr/local/bin/ws-cli

VOLUME ["/data"]

CMD ["/usr/local/bin/entrypoint.sh"]
