#!/usr/bin/env bash
# shared/install-bun.sh
#
# Installs a pinned Bun binary into /usr/local/bin/bun, verified against the
# release's own SHASUMS256.txt. BUN_VERSION must be set by the caller
# (Dockerfile ARG sourced from shared/versions.env).
set -euo pipefail

: "${BUN_VERSION:?BUN_VERSION must be set (Dockerfile ARG)}"

cd /tmp || exit 1
case "$(dpkg --print-architecture)" in
    amd64) bun_archive="bun-linux-x64.zip"; bun_dir="bun-linux-x64" ;;
    arm64) bun_archive="bun-linux-aarch64.zip"; bun_dir="bun-linux-aarch64" ;;
    *) echo "unsupported architecture for bun" >&2; exit 1 ;;
esac

base_url="https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}"
curl -fsSLO "${base_url}/${bun_archive}"
curl -fsSLO "${base_url}/SHASUMS256.txt"
grep "  ${bun_archive}$" SHASUMS256.txt | sha256sum -c -
rm -rf "/tmp/${bun_dir}"
unzip -q "${bun_archive}" -d /tmp
install -m 0755 "/tmp/${bun_dir}/bun" /usr/local/bin/bun
rm -rf "/tmp/${bun_dir}" "${bun_archive}" SHASUMS256.txt
bun --version
