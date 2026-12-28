#!/usr/bin/env bash
# apps/actions-runner/entrypoint.sh
#
# Registers this container as an --ephemeral GitHub Actions runner and runs
# exactly one job (Approach C from design spike #190: the Quadlet unit carries
# Restart=always, so podman restarts the container after each job and this
# script re-registers a fresh runner). Runs as the non-root `runner` user.
#
# Configuration (injected by the Quadlet unit / EnvironmentFile — never baked):
#   RUNNER_REPO_URL            required  e.g. https://github.com/OWNER/REPO
#   RUNNER_NAME                required  unique per replica (Quadlet passes the
#                                        instance name); --replace reclaims a
#                                        stale registration after crashes
#   RUNNER_LABELS              required  comma-separated, e.g. "Staging"
#   RUNNER_JIT_CONFIG          optional  pre-minted JIT config; used verbatim
#                                        (M3 path, no config.sh state on disk)
#   RUNNER_REGISTRATION_TOKEN  optional  pre-minted registration token; NOTE:
#                                        these expire after ~1 hour, so a
#                                        static token in the env file only
#                                        survives the first restart cycle —
#                                        fine for smoke tests, not steady state
#   GITHUB_PAT                 optional  PAT scoped to runner administration;
#                                        used to mint a fresh registration
#                                        token on every (re)start. This is the
#                                        steady-state credential for M1 unless
#                                        spike #190 lands on something else.
#
# One of RUNNER_JIT_CONFIG / RUNNER_REGISTRATION_TOKEN / GITHUB_PAT must be set.
set -euo pipefail

cd /opt/actions-runner

log() { printf '[entrypoint] %s\n' "$*" >&2; }

die() {
    log "ERROR: $*"
    exit 1
}

# JIT path: credential-less startup, everything is inside the JIT blob.
if [[ -n "${RUNNER_JIT_CONFIG:-}" ]]; then
    jit_config="${RUNNER_JIT_CONFIG}"
    unset RUNNER_JIT_CONFIG GITHUB_PAT RUNNER_REGISTRATION_TOKEN
    log "starting with JIT config"
    exec ./run.sh --jitconfig "${jit_config}"
fi

[[ -n "${RUNNER_REPO_URL:-}" ]] || die "RUNNER_REPO_URL is required"
[[ -n "${RUNNER_NAME:-}" ]] || die "RUNNER_NAME is required"
[[ -n "${RUNNER_LABELS:-}" ]] || die "RUNNER_LABELS is required"

# https://github.com/OWNER/REPO -> https://api.github.com/repos/OWNER/REPO
# https://github.com/ORG      -> https://api.github.com/orgs/ORG
repo_path="${RUNNER_REPO_URL#https://github.com/}"
[[ "${repo_path}" != "${RUNNER_REPO_URL}" ]] \
    || die "RUNNER_REPO_URL must start with https://github.com/"
repo_path="${repo_path%/}"
if [[ "${repo_path}" == */* ]]; then
    api_base="https://api.github.com/repos/${repo_path}"
else
    api_base="https://api.github.com/orgs/${repo_path}"
fi

token="${RUNNER_REGISTRATION_TOKEN:-}"
if [[ -z "${token}" && -n "${GITHUB_PAT:-}" ]]; then
    log "minting registration token via API"
    response="$(curl -sS -X POST \
        -H "Accept: application/vnd.github+json" \
        -H "Authorization: Bearer ${GITHUB_PAT}" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "${api_base}/actions/runners/registration-token")"
    token="$(echo "${response}" | jq -r '.token // empty')"
    if [[ -z "${token}" ]]; then
        log "API response: ${response}"
        die "failed to mint a registration token"
    fi
fi
[[ -n "${token}" ]] || die "no credential: set GITHUB_PAT, RUNNER_REGISTRATION_TOKEN, or RUNNER_JIT_CONFIG"

log "registering ephemeral runner '${RUNNER_NAME}' (labels: ${RUNNER_LABELS})"
./config.sh \
    --unattended \
    --ephemeral \
    --replace \
    --disableupdate \
    --url "${RUNNER_REPO_URL}" \
    --token "${token}" \
    --name "${RUNNER_NAME}" \
    --labels "${RUNNER_LABELS}" \
    --work _work

# Secret-zero hygiene: job steps run as children of run.sh and must not see
# the pool's registration credential in their environment (#186).
unset GITHUB_PAT RUNNER_REGISTRATION_TOKEN token

exec ./run.sh
