# syntax=docker/dockerfile:1.7

# Pin the exact multi-architecture Node.js/Debian image so rebuilds use the same
# audited base until this digest is deliberately updated.
FROM node:22.21.1-bookworm-slim@sha256:25b3eb23a00590b7499f2a2ce939322727fcce1b15fdd69754fcd09536a3ae2c

# Pin Codex independently so image rebuilds do not silently change CLI behavior.
ARG CODEX_VERSION=0.171.0
ARG PNPM_VERSION=10.20.0

# Keep package installation non-interactive and provide a UTF-8 locale for
# source files, terminal output, and subprocesses launched by Codex. PNPM_HOME
# gives pnpm a deterministic location for globally installed executables.
ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    PNPM_HOME=/opt/pnpm \
    PATH=/opt/pnpm:${PATH}

# Install a general-purpose coding baseline. Project-specific SDKs can be added
# in derived images without weakening the runtime sandbox.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash \
        build-essential \
        ca-certificates \
        curl \
        file \
        git \
        jq \
        less \
        openssh-client \
        pkg-config \
        procps \
        python3 \
        python3-pip \
        python3-venv \
        ripgrep \
        unzip \
        zip \
    && rm -rf /var/lib/apt/lists/*

# Activate a pinned pnpm through Node's bundled Corepack, install the official
# Codex CLI globally, verify it, and discard unreferenced package-store data.
RUN corepack enable \
    && corepack prepare "pnpm@${PNPM_VERSION}" --activate \
    && pnpm add --global "@openai/codex@${CODEX_VERSION}" \
    && codex --version \
    && pnpm store prune

# Create fixed mount points for the temporary home, workspace, and session store.
RUN mkdir -p /home/codex /workspace /var/lib/codex-history \
    && chown node:node /home/codex /workspace /var/lib/codex-history

# Keep authentication bootstrap logic in a small auditable entrypoint rather
# than placing credentials or shell fragments in an image layer.
COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/codex-entrypoint
LABEL io.codex-sandbox.entrypoint-version="1"

# Run Codex and every command it launches without root privileges.
USER node

# Make the one explicitly mounted host directory the default Codex workspace.
WORKDIR /workspace

# Authenticate into ephemeral CODEX_HOME, then replace this process with Codex.
ENTRYPOINT ["/usr/local/bin/codex-entrypoint"]
