#!/usr/bin/env bash
# apps/netbox-with-plugins/test.sh
#
# End-to-end validation for netbox-with-plugins:
#   1. Image invariants (venv, uv, plugins.py, uv pip check, static files)
#   2. Boot temporary Postgres 18 + Valkey 9.1 on an isolated Docker network
#   3. Run migrations, `manage.py check`, and assert every required plugin
#      actually loaded via `apps.is_installed()` (NetBox silently skips
#      plugins outside its supported version range)
#   4. Apply a settings baseline with apply-plugin-settings.py: it changes the
#      database, a second run changes nothing, and an unknown field fails
#
# Usage: ./apps/netbox-with-plugins/test.sh IMAGE
set -euo pipefail

IMAGE="${1:?usage: $0 IMAGE}"
FAILURES=0
CONTAINERS=()
NETWORK=""

# Pin test helper images to match the deployed Compose stack.
POSTGRES_IMAGE="docker.io/library/postgres:18.7-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5"
VALKEY_IMAGE="docker.io/valkey/valkey:9.1.5-alpine@sha256:c2047d12bffb8c00e1aafbb2b64322250bc3ca09a3da7e0cb740d678969e94bc"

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

cleanup() {
    for cid in "${CONTAINERS[@]}"; do
        "${ENGINE}" rm -f "${cid}" >/dev/null 2>&1 || true
    done
    if [ -n "${NETWORK}" ]; then
        "${ENGINE}" network rm "${NETWORK}" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

echo "Running netbox-with-plugins validation against ${IMAGE} using ${ENGINE}..."

# ── 1. Image invariants & dependency check ──────────────────────────────────
echo "[1/4] Image invariants & dependency consistency"
if "${ENGINE}" run --rm --user "999:0" --entrypoint /bin/bash "${IMAGE}" -c '
    set -euo pipefail
    test -x /opt/netbox/venv/bin/python
    test -x /usr/local/bin/uv
    test -f /etc/netbox/config/plugins.py
    test -d /opt/netbox/netbox/static
    /usr/local/bin/uv pip check --python /opt/netbox/venv/bin/python
    /opt/netbox/venv/bin/python -c "
import importlib.metadata as m
for pkg in (\"netbox-proxbox\", \"netbox-unifi-sync\", \"netbox-plugin-dns\"):
    print(f\"{pkg}=={m.version(pkg)}\")
"
'; then
    pass "venv, uv, plugins.py, static dir, and pip check passed as uid 999"
else
    fail "image invariant check failed"
fi

# ── 2. Ephemeral Postgres + Valkey for Django migrate & plugin load ─────────
echo "[2/4] Starting temporary Postgres 18 and Valkey 9.1"
SUFFIX="$(date +%s)-$$"
NETWORK="netbox-test-${SUFFIX}"
PG_NAME="netbox-test-pg-${SUFFIX}"
VK_NAME="netbox-test-vk-${SUFFIX}"
TEST_DB_PW="ci-ephemeral-db-pw-${SUFFIX}"
TEST_SECRET="$(printf 'ci-test-key-%040d' 0)"

"${ENGINE}" network create "${NETWORK}" >/dev/null

"${ENGINE}" run -d --name "${PG_NAME}" --network "${NETWORK}" \
    -e "POSTGRES_DB=netbox" \
    -e "POSTGRES_USER=netbox" \
    -e "POSTGRES_PASSWORD=${TEST_DB_PW}" \
    "${POSTGRES_IMAGE}" >/dev/null
CONTAINERS+=("${PG_NAME}")

"${ENGINE}" run -d --name "${VK_NAME}" --network "${NETWORK}" \
    "${VALKEY_IMAGE}" >/dev/null
CONTAINERS+=("${VK_NAME}")

PG_READY=0
for _ in $(seq 1 45); do
    if "${ENGINE}" exec "${PG_NAME}" pg_isready -q -U netbox -d netbox >/dev/null 2>&1; then
        PG_READY=1
        break
    fi
    sleep 1
done
if [ "${PG_READY}" -eq 1 ]; then
    pass "Postgres 18 ready"
else
    fail "Postgres 18 did not become ready"
    "${ENGINE}" logs "${PG_NAME}" >&2 || true
fi

VK_READY=0
for _ in $(seq 1 30); do
    if [ "$("${ENGINE}" exec "${VK_NAME}" valkey-cli ping 2>/dev/null || true)" = "PONG" ]; then
        VK_READY=1
        break
    fi
    sleep 1
done
if [ "${VK_READY}" -eq 1 ]; then
    pass "Valkey 9.1 ready"
else
    fail "Valkey 9.1 did not become ready"
    "${ENGINE}" logs "${VK_NAME}" >&2 || true
fi

# ── 3. Migrations, Django check, and plugin registration assertion ──────────
echo "[3/4] Running migrations, manage.py check, and apps.is_installed() assertions"
NETBOX_ENV=(
    -e "DB_HOST=${PG_NAME}"
    -e "DB_NAME=netbox"
    -e "DB_USER=netbox"
    -e "DB_PASSWORD=${TEST_DB_PW}"
    -e "DB_POOL=false"
    -e "METRICS_ENABLED=false"
    -e "REDIS_HOST=${VK_NAME}"
    -e "REDIS_CACHE_HOST=${VK_NAME}"
    -e "REDIS_CACHE_DATABASE=1"
    -e "SECRET_KEY=${TEST_SECRET}"
    -e "ALLOWED_HOSTS=localhost"
)
if "${ENGINE}" run --rm --user "999:0" --network "${NETWORK}" "${NETBOX_ENV[@]}" \
    --entrypoint /bin/bash "${IMAGE}" -c '
        set -euo pipefail
        cd /opt/netbox/netbox
        /opt/netbox/venv/bin/python manage.py migrate --no-input
        /opt/netbox/venv/bin/python manage.py check
        /opt/netbox/venv/bin/python -c "
import os, django
os.environ.setdefault(\"DJANGO_SETTINGS_MODULE\", \"netbox.settings\")
django.setup()
from django.apps import apps
from django.conf import settings
required = [\"netbox_proxbox\", \"netbox_unifi_sync\", \"netbox_dns\"]
print(\"Configured PLUGINS:\", settings.PLUGINS)
missing = [p for p in required if not apps.is_installed(p)]
if missing:
    raise SystemExit(f\"Missing/skipped plugins: {missing}\")
for p in required:
    cfg = apps.get_app_config(p)
    print(f\"LOADED: {p} ({cfg.verbose_name})\")
"
    '; then
    pass "migrations, system check, and all 3 plugins loaded cleanly"
else
    fail "migration, system check, or plugin load verification failed"
fi

# ── 4. Plugin settings baseline ─────────────────────────────────────────────
# These are the fields the deployment sets. A
# plugin upgrade that renames one must fail here, not silently on a host.
echo "[4/4] Applying the plugin settings baseline"
apply_settings() {
    printf '%s' "$1" | "${ENGINE}" run --rm -i --user "999:0" --network "${NETWORK}" \
        "${NETBOX_ENV[@]}" --entrypoint /opt/netbox/venv/bin/python "${IMAGE}" \
        /opt/netbox/apply-plugin-settings.py
}
BASELINE='{
  "netbox_proxbox": {
    "allow_private_ips": true, "delete_orphans": false,
    "expose_internal_errors": false, "netbox_to_proxmox_enabled": false,
    "overwrite_device_custom_fields": false, "overwrite_device_description": false,
    "overwrite_device_role": false, "overwrite_device_status": false,
    "overwrite_device_tags": false, "overwrite_device_type": false,
    "ssrf_protection_enabled": true,
    "sync_mode_cluster": "always", "sync_mode_ip_address": "disabled",
    "sync_mode_mac": "always", "sync_mode_node": "disabled",
    "sync_mode_sdn": "disabled", "sync_mode_sdn_bgp": "disabled",
    "sync_mode_storage": "disabled", "sync_mode_vm": "always",
    "sync_mode_vm_interface": "always", "sync_mode_vm_template": "disabled"
  },
  "netbox_unifi_sync": {
    "cleanup_enabled": false, "dhcp_auto_discover": false,
    "dhcp_writeback_enabled": false, "sync_cables": false,
    "sync_client_ips": false, "sync_dhcp_ranges": false,
    "sync_prefixes": false, "sync_stale_cleanup": false,
    "sync_vlans": false, "sync_wlans": false, "verify_ssl_default": true
  }
}'
if FIRST="$(apply_settings "${BASELINE}")" && [[ "${FIRST}" == *"changed: netbox_unifi_sync.sync_stale_cleanup"* ]] &&
    [[ "${FIRST}" == *"changed: netbox_proxbox.sync_mode_ip_address"* ]]; then
    pass "baseline changes both plugins"
else
    fail "baseline did not change both plugins: ${FIRST:-<no output>}"
fi
if SECOND="$(apply_settings "${BASELINE}")" && [[ "${SECOND}" != *"changed:"* ]]; then
    pass "a second run changes nothing"
else
    fail "baseline is not idempotent: ${SECOND:-<no output>}"
fi
if apply_settings '{"netbox_proxbox": {"no_such_setting": true}}' >/dev/null 2>&1; then
    fail "an unknown setting was accepted"
else
    pass "an unknown setting is rejected"
fi

if [ "${FAILURES}" -gt 0 ]; then
    echo "FAILED: ${FAILURES} check(s) failed for ${IMAGE}." >&2
    exit 1
fi
echo "PASSED: ${IMAGE} passed all netbox-with-plugins checks."
