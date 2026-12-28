# check=skip=InvalidDefaultArgInFrom
# apps/actions-runner/Dockerfile
#
# GitHub Actions runner image for the rootless-podman runner pools (M1, #186).
# One image serves both the Staging and Production pools — env identity comes
# entirely from what is injected at container start (labels, repo URL,
# secret-zero env file), never from the image itself.
#
# Build context is the REPO ROOT (paths below are repo-root-relative).
# Shared tool pins live in shared/versions.env (single source) and are
# passed in as build args; the bare `ARG` declarations below carry no
# defaults, so a build without them fails loudly instead of drifting:
#   set -a; . shared/versions.env; set +a
#   podman build --build-arg GH_VERSION="$GH_VERSION" --build-arg UV_VERSION="$UV_VERSION" \
#       --build-arg BASE_IMAGE="$BASE_IMAGE" --build-arg RUNNER_AGENT_IMAGE="$RUNNER_AGENT_IMAGE" \
#       -f apps/actions-runner/Dockerfile -t localhost/gha-runner:local .
#
# Invariants (issue #186 / SPEC V1,V11):
#   - No credential of any kind is baked into any layer.
#   - The runner process runs as the non-root `runner` user; there is no sudo
#     in the image. CI bootstrap paths already support this (CI=true skips the
#     sudo/apt branches of setup-env.sh). NOTE for the CI wiring sub-issue:
#     fetch-ssh-keys's 1Password/install-cli-action step must be guarded to
#     skip installation when `op` is already present (it is baked here).
#   - Registration is handled by entrypoint.sh (--ephemeral, Approach C from
#     spike #190). Re-check against #190's final design doc before GA.

# Base image + runner agent image refs: single-sourced in
# shared/versions.env, passed in as build args (no defaults here).
ARG BASE_IMAGE
ARG RUNNER_AGENT_IMAGE

# Source of the runner agent. GitHub's official runner image builds itself by
# extracting the same actions-runner-linux-x64-<version>.tar.gz this file used
# to download, so the agent tree taken below is the identical set of files — but
# a container reference can be pinned as `tag@sha256:` in
# shared/versions.env, where Renovate's regex manager captures tag and
# digest from the same line and bumps them ATOMICALLY. The previous tarball
# pin split the
# version and its checksum across two ARGs, and Renovate (hosted, so
# `postUpgradeTasks` is unavailable) can only ever write one of them, so every
# runner bump failed checksum verification until a human hand-supplied the
# other half. Pinning a digest is also strictly stronger: the container runtime
# enforces it on every pull, not one `sha256sum -c` at build time.
#
# This is a build stage ONLY, deliberately not the base image. Upstream ships
# its own Microsoft .NET runtime-deps userland plus sudo, Docker CLI, Buildx
# and Kubernetes container hooks for ARC — none of which belongs in a
# rootless-podman pool image, and `sudo` would break a #186 invariant outright.
# Keep this current: `--disableupdate` means the image pin is the agent's only
# version authority, and GitHub stops sending jobs to deprecated agents. A pin
# left behind took the whole pool down (2.336.0 -> "Runner version v2.336.0 is
# deprecated and cannot receive messages").
FROM ${RUNNER_AGENT_IMAGE} AS runner-agent

FROM ${BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8

# Configure apt retries/timeouts and install ca-certificates from the stock
# HTTP archive BEFORE switching ubuntu.sources to mirror://mirrors.ubuntu.com/US.txt.
# Minimal ubuntu:26.04 ships with no CA bundle yet, so switching to US.txt
# (which includes HTTPS mirrors) before ca-certificates is installed causes
# apt-get to fail TLS verification (error:0A000086:certificate verify failed).
# Bounded 3-attempt retry with list cleanup handles transient upstream index
# sync 404s. Never disable TLS peer verification.
RUN set -eux; \
    printf '%s\n' \
        'Acquire::Retries "3";' \
        'Acquire::http::Timeout "30";' \
        'Acquire::https::Timeout "30";' \
        > /etc/apt/apt.conf.d/99-resilience; \
    for attempt in 1 2 3; do \
        if apt-get update && apt-get install -y --no-install-recommends ca-certificates; then \
            break; \
        fi; \
        if [ "${attempt}" -eq 3 ]; then \
            exit 1; \
        fi; \
        echo "ca-certificates install failed (attempt ${attempt}); retrying" >&2; \
        rm -rf /var/lib/apt/lists/*; \
        sleep 5; \
    done; \
    rm -rf /var/lib/apt/lists/*

# Use APT's built-in mirror method rather than hand-rolling a mirror list. The
# list is the 83-mirror US country file; apt fetches each index/package from the
# first mirror that serves it and moves on when one is broken (archive.ubuntu.com
# served a 404 resolute-updates index, then trickled at ~31 kB/s). The global
# mirrors.ubuntu.com/mirrors.txt currently returns only archive.ubuntu.com, so
# the country list is the useful one. Security stays on its canonical host, and
# retries/timeouts stop a trickling mirror from hanging a layer forever.
# Only switch after ca-certificates is installed above so HTTPS mirrors verify.
#
# Base tooling the CI jobs expect on a runner (see setup-env.sh CI path,
# .github/actions/fetch-ssh-keys). Deliberately no sudo.
RUN set -eux; \
    sed -i -E \
        's#^URIs: http://archive\.ubuntu\.com/ubuntu.*#URIs: mirror://mirrors.ubuntu.com/US.txt#' \
        /etc/apt/sources.list.d/ubuntu.sources; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        curl \
        git \
        gnupg \
        gzip \
        jq \
        openssh-client \
        python3 \
        python3-venv \
        rsync \
        tar \
        unzip \
        xz-utils \
        zstd; \
    rm -rf /var/lib/apt/lists/*

# Shared pin from shared/versions.env (single source, Renovate-bumped),
# passed in as a build arg — no default here by design.
ARG UV_VERSION

# uv may download a managed CPython when the repo's `.python-version` asks for
# a version this image does not ship (Renovate bumps that pin). Pinning the
# preference to the system interpreter would fail every `uv sync` on such a
# bump, so leave it at uv's default and let the host uv cache (below) warm the pinned
# interpreter in the host uv cache.

# 1Password CLI — baked (issue #186: "Baked, not installed per-job").
# Shared installer script (also used by the paseo-with-agents image); same
# repo/keyring layout as setup-env.sh configures on the pet hosts.
COPY --chmod=0755 shared/install-1password-cli.sh /tmp/install-1password-cli.sh
RUN /tmp/install-1password-cli.sh && rm -f /tmp/install-1password-cli.sh

# uv — pinned to the shared shared/versions.env value (the same pin
# setup-env.sh installs for local dev), system-wide so every user shares one
# binary. Versioned-URL form only:
# `env UV_VERSION=x sh install.sh` silently ignores the pin and installs
# latest (confirmed live; same form as containers/paseo/Containerfile).
RUN curl -LsSf "https://astral.sh/uv/${UV_VERSION}/install.sh" -o /tmp/uv-install.sh \
    && head -n 1 /tmp/uv-install.sh | grep -q '^#!/' \
    && env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 \
        sh /tmp/uv-install.sh \
    && rm -f /tmp/uv-install.sh \
    && uv --version

# GitHub CLI — baked so the workflows that use `gh` (pr-staging-validation's
# resolve/report, and the hosted-only watchers) can run on the pool without
# spending billed hosted minutes. The tarball comes from the release itself:
# old releases stay downloadable, so a rebuild before Renovate lands the next
# bump still works (an apt repo serves only the newest version). The checksum
# ships in that same release, so there is no second ARG for Renovate to
# co-update — the split-pin failure mode described for the agent above.
# Shared pin from shared/versions.env (single source, Renovate-bumped),
# passed in as a build arg — no default here by design.
ARG GH_VERSION
# Shared installer script (also used by the paseo-with-agents image); the
# body below is the arch-detecting form this file already ran inline.
COPY --chmod=0755 shared/install-gh.sh /tmp/install-gh.sh
RUN GH_VERSION="${GH_VERSION}" /tmp/install-gh.sh && rm -f /tmp/install-gh.sh

# Non-root runner user. ubuntu:24.04 ships an `ubuntu` user on uid 1000;
# replace it so the runner owns the conventional first uid.
RUN userdel -r ubuntu 2>/dev/null || true \
    && useradd --create-home --uid 1000 --shell /bin/bash runner

# GitHub Actions runner agent, pinned by the image digest above.
# --disableupdate is passed at config time (entrypoint.sh): the image pin is the
# only version authority, and updates ship as image rebuilds (reproducibility
# goal of #186).
#
# installdependencies.sh runs HERE rather than being inherited from upstream, so
# the agent's OS-level libraries (libicu, libssl, krb5) come from THIS image's
# Ubuntu — the one it will actually execute on.
#
# Upstream stages the agent in its runner user's HOME, so the copy also picks up
# that user's skel dotfiles and the ARC-only k8s hook bundles. Neither belongs in
# an agent directory, so both are dropped before the layer is committed.
COPY --from=runner-agent --chown=runner:runner /home/runner/ /opt/actions-runner/
# Retry the whole dependency install: it calls apt itself and a mirror that
# failed to serve one .deb can recover on the next attempt.
RUN cd /opt/actions-runner \
    && rm -rf k8s k8s-novolume .bashrc .profile .bash_logout \
    && ( for attempt in 1 2 3; do \
             ./bin/installdependencies.sh && exit 0; \
             echo "installdependencies failed (attempt ${attempt}); retrying"; \
             sleep 10; \
         done; exit 1 ) \
    && rm -rf /var/lib/apt/lists/*

# No dependency caches are baked into this image. The uv wheel cache and
# Galaxy content live in host-backed directories bind-mounted into every
# replica (roles/actions_runner Quadlet: UV_CACHE_DIR=/opt/uv-cache,
# /opt/galaxy), so the first job on a host downloads once and later jobs
# reuse it — while lockfile/content bumps no longer rebuild the image.
# (.github/scripts/galaxy-if-stale.sh populates /opt/galaxy under flock on
# first use per host; it falls back to a workspace-local install anywhere
# the mount is absent.)
RUN mkdir -p /opt/galaxy /opt/uv-cache && chown -R runner:runner /opt/galaxy /opt/uv-cache
USER runner

COPY --chown=root:root --chmod=0755 apps/actions-runner/entrypoint.sh /usr/local/bin/entrypoint.sh

WORKDIR /opt/actions-runner
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
