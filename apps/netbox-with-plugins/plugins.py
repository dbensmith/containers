# Minimal plugin list baked into the image for build-time collectstatic and
# CI validation in test.sh. Runtime configuration is bind-mounted read-only
# over /etc/netbox/config/plugins.py by Ansible.

PLUGINS = [
    "netbox_proxbox",
    "netbox_unifi_sync",
    "netbox_dns",
]

PLUGINS_CONFIG = {
    "netbox_proxbox": {},
    "netbox_unifi_sync": {},
    "netbox_dns": {},
}
