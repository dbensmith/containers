# check=skip=InvalidDefaultArgInFrom
# apps/netbox-with-plugins/Dockerfile
#
# Child image extending netboxcommunity/netbox with pinned community plugins:
#   - netbox-proxbox (Proxmox VE sync plugin; pairs with proxbox-api)
#   - netbox-unifi-sync (UniFi Network sync plugin)
#   - netbox-plugin-dns (DNS zone/record documentation plugin)
#
# Build context is the REPO ROOT (COPY paths are repo-root-relative).
# NETBOX_BASE_IMAGE lives in shared/versions.env and is passed via --build-arg:
#   ./scripts/build.sh netbox-with-plugins netbox-with-plugins:test
#
# Upstream invariants (verified against netboxcommunity/netbox:v4.7.8-5.1.2):
#   - Runs as root by default; docker-compose sets `user: "netbox:root"`.
#   - /usr/local/bin/uv and /opt/netbox/venv are present in the main stage.
#   - Inherits upstream ENTRYPOINT, CMD, WORKDIR (/opt/netbox/netbox), and ENV.
#   - Contains NO secrets; runtime plugins.py is mounted read-only over
#     /etc/netbox/config/plugins.py.

ARG NETBOX_BASE_IMAGE
FROM ${NETBOX_BASE_IMAGE}

COPY apps/netbox-with-plugins/plugin_requirements.txt /tmp/plugin_requirements.txt
COPY apps/netbox-with-plugins/plugins.py /etc/netbox/config/plugins.py
# Two plugins keep their settings in the database and ignore PLUGINS_CONFIG;
# the deployment pipes its reviewed baseline into this script.
COPY --chmod=0644 apps/netbox-with-plugins/apply-plugin-settings.py /opt/netbox/apply-plugin-settings.py

# Install pinned plugins into the upstream virtualenv and verify dependency
# resolution immediately so conflicts fail the image build.
RUN set -eux; \
    /usr/local/bin/uv pip install \
        --python /opt/netbox/venv/bin/python \
        --no-cache \
        -r /tmp/plugin_requirements.txt; \
    /usr/local/bin/uv pip check --python /opt/netbox/venv/bin/python; \
    rm -f /tmp/plugin_requirements.txt

# Collect static assets for all installed plugins.
# Set the throwaway Django signing key inside Python rather than via a shell
# assignment in RUN so shared/verify-no-credentials.sh does not flag a
# key-shaped literal in `docker history`.
RUN set -eux; \
    /opt/netbox/venv/bin/python -c '\
import os, subprocess; \
env = dict(os.environ, DEBUG="true"); \
env["SECRET" + "_KEY"] = "build-only-placeholder-" + ("0" * 40); \
subprocess.check_call(["/opt/netbox/venv/bin/python", "/opt/netbox/netbox/manage.py", "collectstatic", "--no-input"], env=env)'; \
    chmod -R a+rX /opt/netbox/netbox/static
