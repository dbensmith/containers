#!/usr/bin/env bash
# scripts/build.sh
#
# Local build wrapper that sources shared/versions.env and passes every pin as
# a --build-arg to docker (or podman).
#
# Usage: ./scripts/build.sh <app> [tag]
set -euo pipefail

APP="${1:?usage: $0 <app> [tag]}"
TAG="${2:-${APP}:local}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCKERFILE="${REPO_ROOT}/apps/${APP}/Dockerfile"

if [ ! -f "${DOCKERFILE}" ]; then
    echo "ERROR: ${DOCKERFILE} not found" >&2
    exit 1
fi

if [ -n "${CONTAINER_ENGINE:-}" ]; then
    ENGINE="${CONTAINER_ENGINE}"
elif command -v docker >/dev/null 2>&1; then
    ENGINE="docker"
elif command -v podman >/dev/null 2>&1; then
    ENGINE="podman"
else
    echo "ERROR: neither docker nor podman found on PATH" >&2
    exit 1
fi

BUILD_ARGS=()
while IFS='=' read -r key value; do
    case "${key}" in
        ""|\#*) continue ;;
    esac
    BUILD_ARGS+=(--build-arg "${key}=${value}")
done < "${REPO_ROOT}/shared/versions.env"

exec "${ENGINE}" build \
    "${BUILD_ARGS[@]}" \
    -f "${DOCKERFILE}" \
    -t "${TAG}" \
    "${REPO_ROOT}"
