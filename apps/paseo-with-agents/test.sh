#!/usr/bin/env bash
# apps/paseo-with-agents/test.sh
#
# End-to-end validation for paseo-with-agents:
#   1. Image config invariants (USER root, ENTRYPOINT, WORKDIR, HEALTHCHECK)
#   2. CLI matrix execution as uid 1000 under tmpfs /tmp
#   3. Headless SSH commit signing, git credential store, gh token, env injection
#   4. Live boot with empty /home/paseo bind mount (port 6767, CLIs on PATH, uid 1000)
#
# Usage: ./apps/paseo-with-agents/test.sh IMAGE
set -euo pipefail

IMAGE="${1:?usage: $0 IMAGE}"
FAILURES=0
CONTAINERS=()
TMPDIRS=()

fail() {
    printf '  FAIL: %s\n' "$1" >&2
    FAILURES=$((FAILURES + 1))
}

pass() {
    printf '  ok: %s\n' "$1"
}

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

ENGINE_EXTRA_FLAGS=()
if [ "${ENGINE}" = "podman" ] && [ "$(id -u)" -ne 0 ]; then
    if podman run --rm --userns=keep-id:uid=1000,gid=1000 --entrypoint /bin/true "${IMAGE}" >/dev/null 2>&1; then
        ENGINE_EXTRA_FLAGS=(--userns=keep-id:uid=1000,gid=1000)
    elif podman run --rm --userns=keep-id --entrypoint /bin/true "${IMAGE}" >/dev/null 2>&1; then
        ENGINE_EXTRA_FLAGS=(--userns=keep-id)
    fi
fi

cleanup() {
    for cid in "${CONTAINERS[@]}"; do
        "${ENGINE}" rm -f "${cid}" >/dev/null 2>&1 || true
    done
    for dir in "${TMPDIRS[@]}"; do
        rm -rf "${dir}" 2>/dev/null || "${ENGINE}" run --rm -v "${dir}:/target" --entrypoint /bin/rm "${IMAGE}" -rf /target/* /target/.[!.]* 2>/dev/null || true
        rm -rf "${dir}" 2>/dev/null || true
    done
}
trap cleanup EXIT

wait_for_health() {
    local cid="$1"
    local host_port
    host_port="$("${ENGINE}" port "${cid}" 6767/tcp | head -n 1 | awk -F: '{print $NF}')"
    if [ -z "${host_port}" ]; then
        echo "could not resolve mapped port 6767 for ${cid}" >&2
        return 1
    fi
    for _ in $(seq 1 45); do
        if curl -fsS "http://127.0.0.1:${host_port}/api/health" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    echo "daemon did not become healthy on port ${host_port}; logs:" >&2
    "${ENGINE}" logs "${cid}" >&2 || true
    return 1
}

echo "Running paseo-with-agents validation against ${IMAGE} using ${ENGINE}..."

# ── 1. Image config invariants ───────────────────────────────────────────────
echo "[1/4] Image config invariants"
IMG_USER="$("${ENGINE}" inspect --format '{{.Config.User}}' "${IMAGE}")"
IMG_ENTRY="$("${ENGINE}" inspect --format '{{json .Config.Entrypoint}}' "${IMAGE}")"
IMG_WORKDIR="$("${ENGINE}" inspect --format '{{.Config.WorkingDir}}' "${IMAGE}")"
IMG_HC="$("${ENGINE}" inspect --format '{{json .Config.Healthcheck}}' "${IMAGE}")"

if [ -z "${IMG_USER}" ]; then
    pass "Config.User is empty (root)"
else
    fail "Config.User must be empty (root), got: ${IMG_USER}"
fi

if [ "${IMG_ENTRY}" = '["/usr/bin/tini","--","/usr/local/bin/paseo-docker-entrypoint"]' ]; then
    pass "Config.Entrypoint matches upstream tini -> paseo-docker-entrypoint"
else
    fail "unexpected Config.Entrypoint: ${IMG_ENTRY}"
fi

if [ "${IMG_WORKDIR}" = "/workspace" ]; then
    pass "Config.WorkingDir is /workspace"
else
    fail "Config.WorkingDir must be /workspace, got: ${IMG_WORKDIR}"
fi

if [ -n "${IMG_HC}" ] && [ "${IMG_HC}" != "null" ]; then
    pass "Config.Healthcheck inherited from base image"
else
    fail "Config.Healthcheck missing"
fi

# ── 2. CLI matrix as uid 1000 under tmpfs /tmp ──────────────────────────────
echo "[2/4] CLI matrix as uid 1000 under tmpfs /tmp"
if "${ENGINE}" run --rm "${ENGINE_EXTRA_FLAGS[@]}" \
    --user 1000:1000 \
    --tmpfs /tmp:size=256m,mode=1777 \
    --entrypoint /bin/bash "${IMAGE}" -c '
        set -euo pipefail
        for b in claude opencode agy omp bun gh uv op apm git; do
            command -v "$b"
            "$b" --version
        done
        command -v ssh-keygen
        command -v gsd-core
    '; then
    pass "all CLIs resolved and ran as uid 1000 with tmpfs /tmp"
else
    fail "CLI matrix check failed"
fi

# ── 2b. Paseo runtime contract for the agent deploy ─────────────────────────
# The agent playbook runs the OGMO plugin sync inside this container via
# `docker exec ... node --input-type=module -` and expects Paseo >= 0.23.0
# (ogmo-paseo-plugin's requirements.paseo) at /usr/local/bin/paseo.
# The sync
# resolves @getpaseo/client/node from the traced /opt/paseo closure and calls
# createHostClient.
echo "[2b/4] Paseo runtime contract"
if "${ENGINE}" run --rm "${ENGINE_EXTRA_FLAGS[@]}" \
    --user 1000:1000 \
    --tmpfs /tmp:size=256m,mode=1777 \
    --entrypoint /bin/bash "${IMAGE}" -c '
        set -euo pipefail
        node --version
        test "$(command -v paseo)" = /usr/local/bin/paseo
        paseo_version="$(paseo --version)"
        echo "paseo ${paseo_version}"
        [[ "${paseo_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]
        printf "%s\n" 0.23.0 "${paseo_version}" | sort -V -C
    '; then
    pass "node runs and paseo is /usr/local/bin/paseo >= 0.23.0"
else
    fail "Paseo runtime contract check failed"
fi

if "${ENGINE}" run --rm "${ENGINE_EXTRA_FLAGS[@]}" \
    --user 1000:1000 \
    --entrypoint node "${IMAGE}" --input-type=module -e '
        import { createRequire } from "node:module";
        import { pathToFileURL } from "node:url";
        const req = createRequire("/opt/paseo/package.json");
        const mod = await import(pathToFileURL(req.resolve("@getpaseo/client/node")).href);
        if (typeof mod.createHostClient !== "function") {
            throw new Error("@getpaseo/client/node does not export createHostClient");
        }
        console.log("createHostClient ok");
    '; then
    pass "@getpaseo/client/node resolves from /opt/paseo and exports createHostClient"
else
    fail "@getpaseo/client/node resolution check failed"
fi

# ── 3. Container identity & headless SSH commit signing ─────────────────────
echo "[3/4] Container identity & headless SSH commit signing"
FIXTURE_DIR="$(mktemp -d /tmp/paseo-identity-test.XXXXXX)"
TMPDIRS+=("${FIXTURE_DIR}")
mkdir -p "${FIXTURE_DIR}/.ssh" "${FIXTURE_DIR}/.config/gh" "${FIXTURE_DIR}/.paseo"
chmod 700 "${FIXTURE_DIR}/.ssh" "${FIXTURE_DIR}/.paseo"
chmod 755 "${FIXTURE_DIR}/.config" "${FIXTURE_DIR}/.config/gh"

TEST_KEY_PATH="${FIXTURE_DIR}/.ssh/id_ed25519_sk"
ssh-keygen -q -t ed25519 -N '' -C 'container-id-test' -f "${TEST_KEY_PATH}"
TEST_PUB_KEY="$(cat "${TEST_KEY_PATH}.pub")"

printf 'code@example.invalid %s\n' "${TEST_PUB_KEY}" > "${FIXTURE_DIR}/.ssh/allowed_signers"
printf 'https://code:dummy_token_123@github.com\n' > "${FIXTURE_DIR}/.git-credentials"
cat <<'EOF_GH' > "${FIXTURE_DIR}/.config/gh/hosts.yml"
github.com:
    user: code
    oauth_token: dummy_gh_token_456
    git_protocol: https
EOF_GH
cat <<'EOF_GIT' > "${FIXTURE_DIR}/.gitconfig"
[user]
	name = code
	email = code@example.invalid
	signingkey = /home/paseo/.ssh/id_ed25519_sk.pub
[gpg]
	format = ssh
[gpg "ssh"]
	allowedSignersFile = /home/paseo/.ssh/allowed_signers
[commit]
	gpgsign = true
[credential]
	helper = store
EOF_GIT
chmod 600 "${TEST_KEY_PATH}" "${FIXTURE_DIR}/.git-credentials" "${FIXTURE_DIR}/.config/gh/hosts.yml"
chmod 644 "${TEST_KEY_PATH}.pub" "${FIXTURE_DIR}/.ssh/allowed_signers" "${FIXTURE_DIR}/.gitconfig"
# On hosts where the invoking user is not uid 1000 (e.g. GitHub Actions ubuntu-latest uid 1001),
# chown the bind-mounted fixture to uid/gid 1000 so --user 1000:1000 can read 0600/0700 files.
FIXTURE_CHOWNED=0
if [ "${ENGINE}" = "docker" ] && [ "$(id -u)" -ne 1000 ] && [ "$(id -u)" -ne 0 ]; then
    "${ENGINE}" run --rm -v "${FIXTURE_DIR}:/target" --entrypoint /bin/chown "${IMAGE}" -R 1000:1000 /target
    FIXTURE_CHOWNED=1
fi

set +e
POSITIVE_OUT="$("${ENGINE}" run --rm "${ENGINE_EXTRA_FLAGS[@]}" \
    --user 1000:1000 -e SSH_AUTH_SOCK= \
    -v "${FIXTURE_DIR}:/home/paseo:Z" \
    --entrypoint /bin/bash "${IMAGE}" -c '
        set -euo pipefail
        WORKDIR=$(mktemp -d /tmp/test-repo.XXXXXX)
        cd "$WORKDIR"
        git init -q -b main
        git config user.name "code"
        git config user.email "code@example.invalid"
        echo "hello" > test.txt
        git add test.txt
        git commit -q -m "signed in container"
        git verify-commit --raw HEAD
        git log -1 --format=%G?
        rm -rf "$WORKDIR"
    ' 2>&1)"
POSITIVE_RC=$?
set -e
if [ "${POSITIVE_RC}" -eq 0 ] && echo "${POSITIVE_OUT}" | grep -q 'Good "git" signature' && [ "$(echo "${POSITIVE_OUT}" | tail -n 1)" = "G" ]; then
    pass "positive commit signing verified (status G)"
else
    fail "positive commit signing failed (rc=${POSITIVE_RC}): ${POSITIVE_OUT}"
fi

if [ "${FIXTURE_CHOWNED}" -eq 1 ]; then
    "${ENGINE}" run --rm -v "${FIXTURE_DIR}:/target" --entrypoint /bin/mv "${IMAGE}" /target/.ssh/id_ed25519_sk.pub /target/.ssh/id_ed25519_sk.pub.bak
else
    mv "${TEST_KEY_PATH}.pub" "${TEST_KEY_PATH}.pub.bak"
fi
set +e
NEGATIVE_OUT="$("${ENGINE}" run --rm "${ENGINE_EXTRA_FLAGS[@]}" \
    --user 1000:1000 -e SSH_AUTH_SOCK= \
    -v "${FIXTURE_DIR}:/home/paseo:Z" \
    --entrypoint /bin/bash "${IMAGE}" -c '
        set -euo pipefail
        WORKDIR=$(mktemp -d /tmp/test-repo.XXXXXX)
        cd "$WORKDIR"
        git init -q -b main
        git config user.name "code"
        git config user.email "code@example.invalid"
        echo "hello" > test.txt
        git add test.txt
        git commit -q -m "should fail"
        rm -rf "$WORKDIR"
    ' 2>&1)"
NEGATIVE_RC=$?
set -e
if [ "${FIXTURE_CHOWNED}" -eq 1 ]; then
    "${ENGINE}" run --rm -v "${FIXTURE_DIR}:/target" --entrypoint /bin/mv "${IMAGE}" /target/.ssh/id_ed25519_sk.pub.bak /target/.ssh/id_ed25519_sk.pub
else
    mv "${TEST_KEY_PATH}.pub.bak" "${TEST_KEY_PATH}.pub"
fi
if [ "${NEGATIVE_RC}" -ne 0 ] && echo "${NEGATIVE_OUT}" | grep -Eqi "(Couldn't load public key|failed to write commit object)"; then
    pass "negative commit signing failed as expected without .pub"
else
    fail "expected failure without .pub (rc=${NEGATIVE_RC}): ${NEGATIVE_OUT}"
fi

set +e
CRED_OUT="$("${ENGINE}" run --rm "${ENGINE_EXTRA_FLAGS[@]}" \
    --user 1000:1000 -e SSH_AUTH_SOCK= \
    -v "${FIXTURE_DIR}:/home/paseo:Z" \
    --entrypoint /bin/bash "${IMAGE}" -c '
        set -euo pipefail
        printf "protocol=https\nhost=github.com\n\n" | git credential fill
    ' 2>&1)"
CRED_RC=$?
set -e
if [ "${CRED_RC}" -eq 0 ] && echo "${CRED_OUT}" | grep -q "username=code" && echo "${CRED_OUT}" | grep -q "password=dummy_token_123"; then
    pass "git credential fill resolved .git-credentials"
else
    fail "git credential fill failed (rc=${CRED_RC}): ${CRED_OUT}"
fi

set +e
GH_OUT="$("${ENGINE}" run --rm "${ENGINE_EXTRA_FLAGS[@]}" \
    --user 1000:1000 -e SSH_AUTH_SOCK= \
    -v "${FIXTURE_DIR}:/home/paseo:Z" \
    --entrypoint /bin/bash "${IMAGE}" -c '
        set -euo pipefail
        gh auth token --hostname github.com
    ' 2>&1)"
GH_RC=$?
set -e
if [ "${GH_RC}" -eq 0 ] && echo "${GH_OUT}" | grep -q "dummy_gh_token_456"; then
    pass "gh auth token read .config/gh/hosts.yml"
else
    fail "gh auth token failed (rc=${GH_RC}): ${GH_OUT}"
fi

set +e
ENV_OUT="$("${ENGINE}" run --rm "${ENGINE_EXTRA_FLAGS[@]}" \
    --user 1000:1000 -e SSH_AUTH_SOCK= \
    -e TEST_PROVIDER_A_API_KEY="dummy_provider_a_key" \
    -e TEST_PROVIDER_B_API_KEY="dummy_provider_b_key" \
    -e TEST_PROVIDER_C_API_KEY="dummy_provider_c_key" \
    -e TEST_PROVIDER_D_API_KEY="dummy_provider_d_key" \
    -v "${FIXTURE_DIR}:/home/paseo:Z" \
    --entrypoint /bin/bash "${IMAGE}" -c '
        set -euo pipefail
        env | grep -E "^TEST_PROVIDER_[ABCD]_API_KEY=" | sort
    ' 2>&1)"
ENV_RC=$?
set -e
EXPECTED_ENV="TEST_PROVIDER_A_API_KEY=dummy_provider_a_key
TEST_PROVIDER_B_API_KEY=dummy_provider_b_key
TEST_PROVIDER_C_API_KEY=dummy_provider_c_key
TEST_PROVIDER_D_API_KEY=dummy_provider_d_key"
if [ "${ENV_RC}" -eq 0 ] && [ "${ENV_OUT}" = "${EXPECTED_ENV}" ]; then
    pass "provider environment variables visible in container"
else
    fail "provider env check failed (rc=${ENV_RC}): ${ENV_OUT}"
fi

# ── 4. Live boot with empty /home/paseo bind mount ──────────────────────────
echo "[4/4] Live boot with empty /home/paseo bind mount"
EMPTY_HOME="$(mktemp -d /tmp/test-paseo-home.XXXXXX)"
TMPDIRS+=("${EMPTY_HOME}")
chmod 0777 "${EMPTY_HOME}"

CID_EMPTY="$("${ENGINE}" run -d "${ENGINE_EXTRA_FLAGS[@]}" \
    -p 127.0.0.1::6767 \
    -v "${EMPTY_HOME}:/home/paseo" \
    -e PASEO_PASSWORD=ci-test \
    -e PASEO_VOICE_MODE_ENABLED=false \
    -e PASEO_DICTATION_ENABLED=false \
    -e PASEO_RELAY_ENABLED=false \
    "${IMAGE}")"
CONTAINERS+=("${CID_EMPTY}")

if wait_for_health "${CID_EMPTY}"; then
    pass "empty-volume container healthy on port 6767"
    if "${ENGINE}" exec --user paseo "${CID_EMPTY}" bash -c '
        set -euo pipefail
        for b in claude opencode agy omp; do
            command -v "$b" >/dev/null
        done
        test "$(stat -c %u /home/paseo/.paseo)" = "1000"
        test "$(stat -c %u /home/paseo/.local/share)" = "1000"
    '; then
        pass "empty-volume boot initialized uid-1000 dirs and CLIs on PATH"
    else
        fail "empty-volume exec verification failed"
    fi
else
    fail "empty-volume container did not become healthy"
fi

if [ "${FAILURES}" -gt 0 ]; then
    echo "FAILED: ${FAILURES} check(s) failed for ${IMAGE}." >&2
    exit 1
fi
echo "PASSED: ${IMAGE} passed all paseo-with-agents checks."
