#!/usr/bin/env bash
# shared/verify-no-credentials.sh
#
# Proves empirically that a built image bakes no credential into any layer.
# Shared by every image this repo publishes to GHCR — originally written for
# the runner image (issue #186 invariant / SPEC V1,V11), generalized here to
# also gate the paseo-with-agents image (v1.1 Paseo Docker migration, IMG-06)
# rather than forking the check. Until this existed the invariant was only
# asserted in a comment; this checks it against the actual built image.
#
# The answer gates whether the ghcr package can be public: anonymous pull is
# only safe if the image genuinely carries nothing sensitive.
#
# Usage: ./shared/verify-no-credentials.sh IMAGE
set -euo pipefail

IMAGE="${1:?usage: $0 IMAGE}"
FAILURES=0

# Auto-detect container engine (prefer docker, fall back to podman)
if [ -n "${CONTAINER_ENGINE:-}" ]; then
    ENGINE="${CONTAINER_ENGINE}"
elif command -v docker >/dev/null 2>&1; then
    ENGINE="docker"
elif command -v podman >/dev/null 2>&1; then
    ENGINE="podman"
else
    echo "FAIL: neither docker nor podman found on PATH" >&2
    exit 1
fi

fail() {
    printf '  FAIL: %s\n' "$1" >&2
    FAILURES=$((FAILURES + 1))
}

pass() { printf '  ok: %s\n' "$1"; }

# ── 1. Build history: no secret-shaped ARG/ENV baked into a layer ───────────
# Catches `ARG GITHUB_TOKEN=...` / `ENV OP_SERVICE_ACCOUNT_TOKEN=...`, the
# classic way a credential ends up permanently readable via `"${ENGINE}" history`.
echo "[1/4] Build history"
history_hits=$(
    "${ENGINE}" history --no-trunc --format '{{.CreatedBy}}' "${IMAGE}" \
        | grep -Ei '(password|secret|credential|api[_-]?key|auth[_-]?token|\bPAT\b|_TOKEN)=[^ ]' \
        || true
)
if [ -n "${history_hits}" ]; then
    fail "secret-shaped assignment in build history:"
    printf '%s\n' "${history_hits}" >&2
else
    pass "no secret-shaped assignments in any layer command"
fi

# ── 2. Image config: no secrets left in the environment ─────────────────────
echo "[2/4] Image environment"
env_hits=$(
    "${ENGINE}" inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${IMAGE}" \
        | grep -Ei '(password|secret|credential|api[_-]?key|auth[_-]?token|_TOKEN)=' \
        || true
)
if [ -n "${env_hits}" ]; then
    fail "secret-shaped variable in image config env:"
    printf '%s\n' "${env_hits}" >&2
else
    pass "no secret-shaped variables in image env"
fi

# Upstream package trees. These are third-party content we merely cache (the
# dependency downloads pull the whole Ansible collection set; the paseo base
# image's own node_modules ships whatever @getpaseo/server depends on), not
# anything we put in the image. They are full of key-shaped strings:
# format-detection literals like `if header == "-----BEGIN OPENSSH PRIVATE
# KEY-----"`, sample keys in module EXAMPLES, and certifi's public CA bundle.
# Scanning them for key *shapes* produces only noise, which is worse than not
# scanning — it trains us to wave the check through. Verified empirically:
# across the 12 collection files the first run flagged, real token prefixes
# matched 0 times. `node_modules` added when generalizing this script for the
# paseo-with-agents image (v1.1 Paseo Docker migration): the vendor base
# image's own `@getpaseo/server` dependency tree includes `dotenv`, whose
# bundled README documents multi-line env values with a sample
# `-----BEGIN RSA PRIVATE KEY-----` block — confirmed present in the
# untouched base image itself, not introduced by any RUN step here.
UPSTREAM_DIRS=(site-packages dist-packages ansible_collections archive-v0 .cache node_modules)

# ── 3. Filesystem: known credential files, in the paths we control ──────────
echo "[3/4] Credential files under our paths"
rootfs=$(mktemp -d)
container=$("${ENGINE}" create "${IMAGE}")
trap '"${ENGINE}" rm -f "${container}" >/dev/null 2>&1 || true; rm -rf "${rootfs}"' EXIT
"${ENGINE}" export "${container}" | tar -x -C "${rootfs}" 2>/dev/null || true

our_paths=(home root etc/actions-runner opt/actions-runner/.credentials home/paseo home/code/repos etc/paseo-seed)
cred_hits=""
for p in "${our_paths[@]}"; do
    [ -e "${rootfs}/${p}" ] || continue
    prune=()
    for d in "${UPSTREAM_DIRS[@]}"; do
        prune+=(-name "${d}" -o)
    done
    # Note: no bare *.pem / *.key. Those match public CA bundles (certifi
    # ships cacert.pem) far more often than anything secret; the named
    # credential files below are what actually indicate a leak.
    found=$(
        find "${rootfs}/${p}" \
            \( "${prune[@]::${#prune[@]}-1}" \) -prune -o \
            \( -name 'id_*' ! -name '*.pub' \
            -o -name '.netrc' \
            -o -name '.git-credentials' \
            -o -name 'auth.json' \
            -o -name 'opencode.db' \
            -o -name '.credentials' \
            -o -name '.credentials_rsaparams' \
            -o -name 'runner-env' \
            -o -name 'hosts.yml' \
            -o -name 'credentials.enc' \
            -o -name '.credentials.json' \
            -o -name 'daemon-keypair.json' \) -print 2>/dev/null || true
    )
    [ -n "${found}" ] && cred_hits="${cred_hits}${found}"$'\n'
done
if [ -n "${cred_hits%$'\n'}" ]; then
    fail "credential-shaped file present:"
    printf '%s' "${cred_hits}" | sed "s|${rootfs}||" >&2
else
    pass "no credential files under ${our_paths[*]}"
fi

# ── 4. Whole filesystem: live token material ────────────────────────────────
# The high-signal check. These prefixes are issued token formats, not generic
# words, so a hit is a real leak rather than a fixture. Scanned across the
# ENTIRE filesystem — a credential's whole problem is turning up where it was
# not meant to be, so scoping this one to our paths would defeat it.
echo "[4/4] Token material (full filesystem)"
# 4a. Issued-token prefixes, no exclusions: these are issued credential
# formats, not words, so a hit is a real leak wherever it lands.
# The generic `sk-` prefix additionally requires a leading non-alphanumeric
# boundary (or line start). It is only three characters, and without the
# boundary it flagged upstream VMware content on the runner image's first
# build after D-06 extended this gate (renovate PR #356, run 36724186501):
# `ScsiDisk-<hex>` canonical device names and base64url RECORD digests such
# as `sha256=_XNsk-BBieo...` (false positives — the `sk-` is mid-token,
# preceded by an alphanumeric character in both). Genuine keys are standalone
# tokens (env assignment, quoted string, line start), so the boundary costs
# no real detections.
#
# `ops_` needs the same boundary for the same reason: TypeScript's diagnostic
# identifiers include `for_await_loops_...`, where `ops_` is preceded by an
# alphanumeric. A 1Password Service Account token is a standalone `ops_...`
# token, so a leading non-alphanumeric boundary keeps the real detection.
token_hits=$(
    grep -rIEl \
        -e 'gh[pousr]_[A-Za-z0-9]{36}' \
        -e 'github_pat_[A-Za-z0-9_]{22,}' \
        -e '(^|[^A-Za-z0-9])ops_[A-Za-z0-9+/=_-]{40,}' \
        -e 'sk-ant-[A-Za-z0-9_-]{20,}' \
        -e '(^|[^A-Za-z0-9])sk-[A-Za-z0-9]{20,}' \
        -e 'AIza[A-Za-z0-9_-]{35}' \
        -e 'nvapi-[A-Za-z0-9_-]{20,}' \
        "${rootfs}" 2>/dev/null | sed "s|${rootfs}||" || true
)
if [ -n "${token_hits}" ]; then
    fail "issued token material (GitHub / 1Password) found in:"
    printf '%s\n' "${token_hits}" >&2
else
    pass "no GitHub or 1Password token material anywhere in the image"
fi

# 4b. Private-key blocks, upstream package trees excluded (see UPSTREAM_DIRS).
# A key header in library source is a parser literal; one in our own content
# is a leak.
exclude_args=()
for d in "${UPSTREAM_DIRS[@]}"; do
    exclude_args+=("--exclude-dir=${d}")
done
key_hits=$(
    grep -rIEl "${exclude_args[@]}" \
        -e 'BEGIN (OPENSSH|RSA|EC|DSA) PRIVATE KEY' \
        "${rootfs}" 2>/dev/null | sed "s|${rootfs}||" || true
)
if [ -n "${key_hits}" ]; then
    fail "private key block outside upstream package trees:"
    printf '%s\n' "${key_hits}" >&2
else
    pass "no private key material outside upstream package trees"
fi

echo
if [ "${FAILURES}" -gt 0 ]; then
    echo "FAILED: ${FAILURES} check(s) — the image carries credential material." >&2
    echo "The ghcr package must NOT be public until this is resolved." >&2
    exit 1
fi
echo "PASSED: ${IMAGE} carries no credential material in any layer."
