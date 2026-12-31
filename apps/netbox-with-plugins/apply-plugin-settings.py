"""Apply a reviewed settings baseline to the NetBox plugins that ignore PLUGINS_CONFIG.

netbox-proxbox and netbox-unifi-sync keep their runtime settings in database
singletons. Values in PLUGINS_CONFIG have no effect on them, and several of
their defaults create, overwrite or clean up objects. This script makes the
baseline explicit and repeatable.

Usage (inside the netbox container):
    python /opt/netbox/apply-plugin-settings.py < plugin-settings.json

Input: {"netbox_proxbox": {"<field>": <value>}, "netbox_unifi_sync": {...}}

Prints one "changed: <plugin>.<field>" line per change and nothing else when
the settings already match. An unknown plugin or field is an error, so a
plugin upgrade that renames a setting fails instead of losing the safeguard.
"""

import json
import os
import sys

import django

sys.path.insert(0, "/opt/netbox/netbox")
os.environ.setdefault("DJANGO_SETTINGS_MODULE", "netbox.settings")
django.setup()

from django.db import transaction  # noqa: E402


def load_proxbox():
    from netbox_proxbox.models import ProxboxPluginSettings

    return ProxboxPluginSettings.get_solo()


def load_unifi_sync():
    from netbox_unifi_sync.services.orchestrator import get_or_create_global_settings

    return get_or_create_global_settings()


LOADERS = {
    "netbox_proxbox": load_proxbox,
    "netbox_unifi_sync": load_unifi_sync,
}


def apply(plugin, wanted):
    settings = LOADERS[plugin]()
    known = {field.name for field in settings._meta.concrete_fields}
    unknown = sorted(set(wanted) - known)
    if unknown:
        raise SystemExit(f"{plugin}: unknown settings: {', '.join(unknown)}")

    changed = [name for name, value in wanted.items() if getattr(settings, name) != value]
    if not changed:
        return []
    for name in changed:
        setattr(settings, name, wanted[name])
    # Validate only what this script sets; the rest belongs to the operator.
    settings.clean_fields(exclude=known - set(changed))
    settings.save()
    return [f"{plugin}.{name}" for name in changed]


def main():
    baseline = json.load(sys.stdin)
    unknown = sorted(set(baseline) - set(LOADERS))
    if unknown:
        raise SystemExit(f"unknown plugins: {', '.join(unknown)}")
    with transaction.atomic():
        changed = [entry for plugin in sorted(baseline) for entry in apply(plugin, baseline[plugin])]
    for entry in changed:
        print(f"changed: {entry}")


if __name__ == "__main__":
    main()
