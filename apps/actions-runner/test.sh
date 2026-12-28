#!/usr/bin/env bash
# apps/actions-runner/test.sh
#
# Static and runtime smoke tests for the actions-runner image.
# Usage: ./apps/actions-runner/test.sh IMAGE
set -euo pipefail

IMAGE="${1:?usage: $0 IMAGE}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DOCKERFILE="${REPO_ROOT}/apps/actions-runner/Dockerfile"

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

echo "[1/2] Static apt/TLS ordering check on apps/actions-runner/Dockerfile"
python3 - "$DOCKERFILE" <<'PY'
import re
import sys
from pathlib import Path

raw = Path(sys.argv[1]).read_text(encoding="utf-8")
active = re.sub(r"(?m)^\s*#.*$", "", raw)

ca_pos = active.find("install -y --no-install-recommends ca-certificates")
mirror_pos = active.find("mirror://mirrors.ubuntu.com/US.txt")
env_pos = active.find("DEBIAN_FRONTEND=noninteractive")
apt_pos = active.find("apt-get update")

errors = []
if env_pos < 0 or apt_pos < 0 or env_pos >= apt_pos:
    errors.append("DEBIAN_FRONTEND=noninteractive must appear before the first apt-get update")
if ca_pos < 0 or mirror_pos < 0 or ca_pos >= mirror_pos:
    errors.append("ca-certificates must be installed before switching to mirror://mirrors.ubuntu.com/US.txt")
if "Verify-Peer" in active:
    errors.append("Dockerfile must never disable apt Verify-Peer")
if errors:
    for err in errors:
        print(f"FAIL: {err}", file=sys.stderr)
    sys.exit(1)
print("  ok: apt/TLS bootstrap ordering valid")
PY

echo "[2/2] Runtime smoke test (${ENGINE})"
"${ENGINE}" run --rm --entrypoint /bin/bash "${IMAGE}" -c '
    set -euo pipefail
    test "$(id -un)" = runner
    test -x /opt/actions-runner/run.sh
    test -n "$(/opt/actions-runner/bin/Runner.Listener --version)"
    test ! -e /opt/actions-runner/k8s
    uv --version
    op --version
    gh --version
'
echo "PASSED: ${IMAGE} passed all actions-runner checks."
