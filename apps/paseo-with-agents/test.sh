#!/usr/bin/env bash
# apps/paseo-with-agents/test.sh
#
# End-to-end validation for paseo-with-agents:
#   1. Image config invariants (USER root, ENTRYPOINT, WORKDIR, HEALTHCHECK)
#   2. CLI matrix execution as uid 1000 under tmpfs /tmp
#   3. Headless SSH commit signing, git credential store, gh token, env injection
#   4. Live boot with empty /home/paseo bind mount (port 6767, plugin running, uid 1000)
#   5. Live boot with pre-existing config.json (merge preserves host keys, seeds plugin)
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
echo "[1/5] Image config invariants"
IMG_USER="$("${ENGINE}" inspect --format '{{.Config.User}}' "${IMAGE}")"
IMG_ENTRY="$("${ENGINE}" inspect --format '{{json .Config.Entrypoint}}' "${IMAGE}")"
IMG_WORKDIR="$("${ENGINE}" inspect --format '{{.Config.WorkingDir}}' "${IMAGE}")"
IMG_HC="$("${ENGINE}" inspect --format '{{json .Config.Healthcheck}}' "${IMAGE}")"

if [ -z "${IMG_USER}" ]; then
    pass "Config.User is empty (root)"
else
    fail "Config.User must be empty (root), got: ${IMG_USER}"
fi

if [ "${IMG_ENTRY}" = '["/usr/bin/tini","--","/usr/local/bin/entrypoint-seed.sh"]' ]; then
    pass "Config.Entrypoint matches tini -> entrypoint-seed.sh"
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
echo "[2/5] CLI matrix as uid 1000 under tmpfs /tmp"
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

# ── 3. Container identity & headless SSH commit signing ─────────────────────
echo "[3/5] Container identity & headless SSH commit signing"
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
    -e SUBQ_API_KEY="dummy_subq_key" \
    -e DEEPSEEK_API_KEY="dummy_deepseek_key" \
    -e NVIDIA_API_KEY="dummy_nvidia_key" \
    -e CONTEXT7_API_KEY="dummy_context7_key" \
    -v "${FIXTURE_DIR}:/home/paseo:Z" \
    --entrypoint /bin/bash "${IMAGE}" -c '
        set -euo pipefail
        env | grep -E "^(SUBQ|DEEPSEEK|NVIDIA|CONTEXT7)_API_KEY=" | sort
    ' 2>&1)"
ENV_RC=$?
set -e
EXPECTED_ENV="CONTEXT7_API_KEY=dummy_context7_key
DEEPSEEK_API_KEY=dummy_deepseek_key
NVIDIA_API_KEY=dummy_nvidia_key
SUBQ_API_KEY=dummy_subq_key"
if [ "${ENV_RC}" -eq 0 ] && [ "${ENV_OUT}" = "${EXPECTED_ENV}" ]; then
    pass "provider environment variables visible in container"
else
    fail "provider env check failed (rc=${ENV_RC}): ${ENV_OUT}"
fi

# ── 4. Live boot with empty /home/paseo bind mount ──────────────────────────
echo "[4/5] Live boot with empty /home/paseo bind mount"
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
        test "$(stat -c %u /home/paseo/.paseo/plugins)" = "1000"
        test "$(stat -c %u /home/paseo/.paseo/config.json)" = "1000"
        paseo plugin ls --json | node -e "
            const fs = require(\"fs\");
            const list = JSON.parse(fs.readFileSync(0, \"utf8\"));
            const p = list.find((x) => x.id === \"paseo-profiles\");
            if (!p || p.status !== \"running\" || p.enabled !== true) {
                console.error(\"unexpected plugin state:\", JSON.stringify(list));
                process.exit(1);
            }
        "
    '; then
        pass "empty-volume boot seeded paseo-profiles (running, uid 1000) and CLIs on PATH"
    else
        fail "empty-volume exec verification failed"
    fi
else
    fail "empty-volume container did not become healthy"
fi

# ── 5. Live boot with pre-existing config.json (merge without overwrite) ───
echo "[5/5] Live boot with pre-existing config.json"
MERGE_HOME="$(mktemp -d /tmp/test-paseo-merge.XXXXXX)"
TMPDIRS+=("${MERGE_HOME}")
mkdir -p "${MERGE_HOME}/.paseo"
cat <<'EOF_CFG' > "${MERGE_HOME}/.paseo/config.json"
{
  "version": 1,
  "daemon": {
    "listen": "0.0.0.0:6767",
    "hostnames": [
      "test-host",
      ".lan"
    ]
  }
}
EOF_CFG
chmod 0777 "${MERGE_HOME}" "${MERGE_HOME}/.paseo"
chmod 0666 "${MERGE_HOME}/.paseo/config.json"

CID_MERGE="$("${ENGINE}" run -d "${ENGINE_EXTRA_FLAGS[@]}" \
    -p 127.0.0.1::6767 \
    -v "${MERGE_HOME}:/home/paseo" \
    -e PASEO_PASSWORD=ci-test \
    -e PASEO_VOICE_MODE_ENABLED=false \
    -e PASEO_DICTATION_ENABLED=false \
    -e PASEO_RELAY_ENABLED=false \
    "${IMAGE}")"
CONTAINERS+=("${CID_MERGE}")

if wait_for_health "${CID_MERGE}"; then
    pass "merge-config container healthy on port 6767"
    if "${ENGINE}" exec --user paseo "${CID_MERGE}" bash -c '
        set -euo pipefail
        node -e "
            const fs = require(\"fs\");
            const cfg = JSON.parse(fs.readFileSync(\"/home/paseo/.paseo/config.json\", \"utf8\"));
            const h = cfg.daemon && cfg.daemon.hostnames;
            if (JSON.stringify(h) !== JSON.stringify([\"test-host\", \".lan\"])) {
                console.error(\"hostnames lost:\", JSON.stringify(cfg));
                process.exit(1);
            }
            if (cfg.pluginsEnabled !== true) {
                console.error(\"pluginsEnabled missing:\", JSON.stringify(cfg));
                process.exit(1);
            }
        "
        paseo plugin ls --json | node -e "
            const fs = require(\"fs\");
            const list = JSON.parse(fs.readFileSync(0, \"utf8\"));
            const p = list.find((x) => x.id === \"paseo-profiles\");
            if (!p || p.status !== \"running\" || p.enabled !== true) {
                console.error(\"unexpected plugin state:\", JSON.stringify(list));
                process.exit(1);
            }
        "
    '; then
        pass "pre-existing config.json preserved and paseo-profiles seeded running"
    else
        fail "merge-config exec verification failed"
    fi
else
    fail "merge-config container did not become healthy"
fi

if [ "${FAILURES}" -gt 0 ]; then
    echo "FAILED: ${FAILURES} check(s) failed for ${IMAGE}." >&2
    exit 1
fi
echo "PASSED: ${IMAGE} passed all paseo-with-agents checks."
