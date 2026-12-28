#!/usr/bin/env bash
# shared/install-gh.sh
#
# Shared GitHub CLI install for the paseo-with-agents and runner images.
# Adopts the runner image's arch-detecting form; the paseo image's previous
# amd64-hardcoded form produced the identical tarball and install on amd64
# (same archive, same sha256-verified checksum line, same install mode).
# The tarball comes from the release itself: old releases stay downloadable,
# so a rebuild before Renovate lands the next bump still works (an apt repo
# serves only the newest version). The checksum ships in that same release,
# so there is no second ARG for Renovate to co-update. GH_VERSION must be
# set by the caller (the ARG in each Containerfile, which Renovate bumps).
set -euo pipefail

: "${GH_VERSION:?GH_VERSION must be set (Containerfile ARG)}"

cd /tmp || exit 1
case "$(dpkg --print-architecture)" in
    amd64) gh_arch=linux_amd64 ;;
    *) echo "unsupported architecture for gh" >&2; exit 1 ;;
esac
gh_archive="gh_${GH_VERSION}_${gh_arch}.tar.gz"
curl -fsSLO "https://github.com/cli/cli/releases/download/v${GH_VERSION}/${gh_archive}"
curl -fsSLO "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_checksums.txt"
grep " ${gh_archive}$" "gh_${GH_VERSION}_checksums.txt" | sha256sum -c -
tar -xzf "${gh_archive}" -C /tmp
install -m 0755 "/tmp/gh_${GH_VERSION}_${gh_arch}/bin/gh" /usr/local/bin/gh
rm -rf "/tmp/gh_${GH_VERSION}_${gh_arch}" "${gh_archive}" "gh_${GH_VERSION}_checksums.txt"
gh --version
