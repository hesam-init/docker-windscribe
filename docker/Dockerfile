# ═══════════════════════════════════════════════════════════════════════════════
# WINDSCRIBE CLI - Fedora + Official Windscribe CLI-only .rpm + 3proxy
# ═══════════════════════════════════════════════════════════════════════════════
# Build settings and mirrors come from .env (see .env.example); empty mirrors = Docker Hub and official Fedora repos
ARG DOCKER_REGISTRY=
ARG FEDORA_VERSION=45
FROM ${DOCKER_REGISTRY:+${DOCKER_REGISTRY}/}fedora:${FEDORA_VERSION:-45}

ARG FEDORA_MIRROR=
ARG WINDSCRIBE_VERSION=2.25.8
ARG WINDSCRIBE_ARCH=amd64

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

# ── Install base system dependencies and 3proxy ──────────────────────────────
RUN dnf install -y --setopt=install_weak_deps=False \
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

# ── Create windscribe runtime user and group (before .rpm so it gets 1000:1000) ──
RUN groupadd -g 1000 windscribe && \
    useradd -m -u 1000 -g 1000 -d /data -s /bin/bash windscribe

# ── Download Windscribe CLI Fedora .rpm from GitHub releases ─────────────────
RUN rpm_url="https://github.com/Windscribe/Desktop-App/releases/download/v${WINDSCRIBE_VERSION}/windscribe-cli_${WINDSCRIBE_VERSION}_${WINDSCRIBE_ARCH}_fedora.rpm" && \
    echo "Downloading ${rpm_url}..." && \
    curl -fsSL -o /tmp/windscribe-cli.rpm "$rpm_url"

# ── Install Windscribe CLI .rpm ──────────────────────────────────────────────
RUN dnf install -y --nogpgcheck --setopt=install_weak_deps=False /tmp/windscribe-cli.rpm

# ── Configure Windscribe CLI symlink and binary permissions ──────────────────
RUN ln -sf /opt/windscribe/windscribe-cli /usr/bin/windscribe-cli && \
    chgrp windscribe /opt/windscribe/Windscribe && \
    chmod 2755 /opt/windscribe/Windscribe

# ── Configure Windscribe platform file and verify binaries ───────────────────
RUN mkdir -p /etc/windscribe && \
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

# ── Clean temporary files and DNF cache ──────────────────────────────────────
RUN dnf clean all && \
    rm -rf /tmp/windscribe-cli.rpm /var/cache/dnf /var/cache/libdnf5 /tmp/* /var/tmp/*

# ── Install runtime scripts ──────────────────────────────────────────────────
COPY scripts/lib/common.sh /usr/local/lib/docker-windscribe/common.sh
COPY scripts/windscribe-entrypoint.sh /usr/local/bin/windscribe-entrypoint
COPY scripts/windscribe-login.sh /usr/local/bin/windscribe-login
COPY scripts/windscribe-logout.sh /usr/local/bin/windscribe-logout
COPY scripts/windscribe-healthcheck.sh /usr/local/bin/windscribe-healthcheck
COPY scripts/windscribe-exec.sh /usr/local/bin/windscribe-exec

# ── Set runtime script permissions ───────────────────────────────────────────
RUN chmod +x \
      /usr/local/bin/windscribe-entrypoint \
      /usr/local/bin/windscribe-login \
      /usr/local/bin/windscribe-logout \
      /usr/local/bin/windscribe-healthcheck \
      /usr/local/bin/windscribe-exec

VOLUME ["/data"]

CMD ["/usr/local/bin/windscribe-entrypoint"]
