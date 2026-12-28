# check=skip=InvalidDefaultArgInFrom
# apps/paseo-with-agents/Dockerfile
#
# The paseo-with-agents child image: the Paseo daemon base
# (ghcr.io/getpaseo/paseo) plus agent CLIs (claude, opencode, omp, agy,
# gsd-core, apm, bun, gh, uv, op), published to
# ghcr.io/<owner>/paseo-with-agents.
#
# Build context is the REPO ROOT (COPY paths are repo-root-relative).
# Every version pin lives in shared/versions.env and is passed in as a build
# arg; bare `ARG` declarations carry no defaults so builds fail loudly when
# invoked without them:
#   ./scripts/build.sh paseo-with-agents paseo-with-agents:test
#
# Base image invariants (verified against ghcr.io/getpaseo/paseo:0.23.0):
#   - NO `USER` directive. The base image runs as root so
#     paseo-docker-entrypoint can create/chown /home/paseo before gosu drops
#     to the non-root `paseo` user (uid/gid 1000).
#   - NO custom `ENTRYPOINT`/`CMD`. Inherits upstream
#     ["/usr/bin/tini", "--", "/usr/local/bin/paseo-docker-entrypoint"].
#   - NO `ENV HOME=...`. The entrypoint reads HOME at runtime; build-time
#     installers use per-RUN `env $IMGBUILD_ENV` (an ARG, never ENV) to keep
#     install-time writes out of the runtime HOME/XDG volume.
#   - NO `WORKDIR` or `HEALTHCHECK` override; inherits /workspace and the
#     base image's /api/health probe.

ARG PASEO_BASE_IMAGE
FROM ${PASEO_BASE_IMAGE}

ARG CLAUDE_CODE_VERSION
ARG OPENCODE_VERSION
ARG OMP_VERSION
ARG OPENGSD_VERSION
ARG APM_VERSION
ARG BUN_VERSION
ARG GH_VERSION
ARG UV_VERSION
ARG AGY_VERSION

# Build-time-only redirection so installers do not write root-owned files
# into the runtime /home/paseo volume or XDG_* directories. Declared as ARG
# (never ENV) so it is not persisted in the image config.
ARG IMGBUILD_ENV="HOME=/tmp/imgbuild XDG_DATA_HOME=/tmp/imgbuild/.local/share XDG_STATE_HOME=/tmp/imgbuild/.local/state XDG_CACHE_HOME=/tmp/imgbuild/.cache XDG_CONFIG_HOME=/tmp/imgbuild/.config"

ENV DEBIAN_FRONTEND=noninteractive

# Base OS packages required by installers, agent CLIs, Git, and SSH signing.
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        gnupg \
        openssh-client \
        unzip \
    && rm -rf /var/lib/apt/lists/*

# Bun — required runtime for @oh-my-pi/pi-coding-agent (omp shebang is bun).
COPY --chmod=0755 shared/install-bun.sh /tmp/install-bun.sh
RUN BUN_VERSION="${BUN_VERSION}" /tmp/install-bun.sh && rm -f /tmp/install-bun.sh

# Global npm agent CLIs. XDG_* vars are redirected alongside HOME because
# @opencode/cli postinstall reads XDG_DATA_HOME/XDG_STATE_HOME directly.
RUN env $IMGBUILD_ENV \
        npm install -g \
        @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION} \
        @opencode/cli@${OPENCODE_VERSION} \
        @oh-my-pi/pi-coding-agent@${OMP_VERSION} \
        @opengsd/gsd-core@${OPENGSD_VERSION} \
    && rm -rf /tmp/imgbuild

# uv — versioned-URL installer form (env UV_VERSION=... ignores the pin).
RUN curl -LsSf "https://astral.sh/uv/${UV_VERSION}/install.sh" \
        | env $IMGBUILD_ENV \
            UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh \
    && env $IMGBUILD_ENV uv --version \
    && rm -rf /tmp/imgbuild

# apm-cli — pure-Python wheel via uv tool install under /usr/local/share/uv so
# it survives /tmp cleanup and tmpfs /tmp mounts at runtime.
RUN env $IMGBUILD_ENV \
        UV_TOOL_BIN_DIR=/usr/local/bin \
        UV_TOOL_DIR=/usr/local/share/uv/tools \
        UV_PYTHON_INSTALL_DIR=/usr/local/share/uv/python \
        uv tool install --python 3.12 apm-cli==${APM_VERSION} \
    && chmod -R a+rX /usr/local/share/uv \
    && rm -rf /tmp/imgbuild

# 1Password CLI (op) and GitHub CLI (gh) via shared checksum-verified scripts.
COPY --chmod=0755 shared/install-1password-cli.sh /tmp/install-1password-cli.sh
RUN /tmp/install-1password-cli.sh && rm -f /tmp/install-1password-cli.sh

COPY --chmod=0755 shared/install-gh.sh /tmp/install-gh.sh
RUN GH_VERSION="${GH_VERSION}" /tmp/install-gh.sh && rm -f /tmp/install-gh.sh

# agy — vendor installer only (verifies sha512 against its manifest). Assert
# the live manifest still matches AGY_VERSION so builds fail loudly on drift.
ARG AGY_MANIFEST_URL=https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_amd64.json
RUN set -eux; \
    manifest="$(curl -fsSL "${AGY_MANIFEST_URL}")"; \
    manifest_version="$(printf '%s' "${manifest}" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"; \
    test "${manifest_version}" = "${AGY_VERSION}"; \
    rm -f /usr/local/bin/agy; \
    curl -fsSL https://antigravity.google/cli/install.sh \
        | env $IMGBUILD_ENV bash -s -- --dir /usr/local/bin; \
    chmod 0755 /usr/local/bin/agy; \
    rm -rf /tmp/imgbuild

# Build-time verification as the non-root paseo user.
RUN set -eux; \
    mkdir -p /tmp/imgbuild; \
    chown -R paseo:paseo /tmp/imgbuild; \
    gosu paseo env $IMGBUILD_ENV bash -c ' \
        set -euo pipefail; \
        for b in claude opencode agy omp bun gh uv op apm git; do \
            command -v "$b"; \
            "$b" --version; \
        done; \
        command -v ssh-keygen; \
        command -v gsd-core; \
    '; \
    rm -rf /tmp/imgbuild
