#!/usr/bin/env bash
# shared/install-1password-cli.sh
#
# Shared 1Password CLI install for the paseo-with-agents and runner images.
# This is byte-for-byte the apt-repo block previously copy-pasted into both
# Containerfiles; same package, keyring layout, and cleanup. Requires curl,
# gnupg, and apt — both images install those in an earlier layer.
set -euo pipefail

arch="$(dpkg --print-architecture)"
case "${arch}" in
    amd64) ;;
    *) echo "unsupported architecture for 1password-cli: ${arch}" >&2; exit 1 ;;
esac

curl -fsSL https://downloads.1password.com/linux/keys/1password.asc \
    | gpg --dearmor --output /usr/share/keyrings/1password-archive-keyring.gpg
echo "deb [arch=amd64 signed-by=/usr/share/keyrings/1password-archive-keyring.gpg] https://downloads.1password.com/linux/debian/amd64 stable main" \
    > /etc/apt/sources.list.d/1password.list
apt-get update
apt-get install -y --no-install-recommends 1password-cli
rm -rf /var/lib/apt/lists/*
