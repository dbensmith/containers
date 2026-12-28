#!/usr/bin/env python3
"""Assert the pinned GitHub Actions runner agent is current and correctly pinned.

Why this exists
---------------
The self-hosted pool pins the agent by image digest and runs
``config.sh --disableupdate``, so the image is the agent's only version
authority. GitHub stops sending jobs to deprecated agents — the replica
registers successfully and then exits with::

    Runner version vX.Y.Z is deprecated and cannot receive messages.

Because the systemd unit is ``Restart=always``, every replica loops forever and
the whole pool silently disappears: jobs queue indefinitely, with no failing
workflow to notice. That is exactly what a stale pin did to both pools.

This gate fails as soon as the pin falls behind the newest published agent, so
the bump lands weeks before GitHub deprecates the pinned version. It also
verifies the ``tag@sha256:`` pair points at each other, so a version bump that
forgets the digest cannot silently keep running the old agent.

Checks
------
1. The pinned version is the newest published ``ghcr.io/actions/actions-runner``
   tag (strict ``X.Y.Z`` — prereleases and ``sha256-*`` tags are ignored).
2. The pinned digest is that tag's real index digest.

Network failure is a failure: this must never report green on an unverifiable
pin.

Usage::

    scripts/check-runner-agent.py            # checks shared/versions.env
"""

from __future__ import annotations

import json
import re
import sys
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from http.client import HTTPException
from pathlib import Path
from typing import TypeVar

T = TypeVar("T")

REPO = Path(__file__).resolve().parents[1]
VERSIONS_ENV = REPO / "shared/versions.env"
IMAGE = "actions/actions-runner"
REGISTRY = "ghcr.io"

PIN_RE = re.compile(
    r"^RUNNER_AGENT_IMAGE=ghcr\.io/actions/actions-runner:"
    r"(?P<version>\d+\.\d+\.\d+)@sha256:(?P<digest>[0-9a-f]{64})\s*$",
    re.MULTILINE,
)
VERSION_RE = re.compile(r"^\d+\.\d+\.\d+$")
MANIFEST_ACCEPT = ", ".join(
    (
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    )
)


def version_key(version: str) -> tuple[int, ...]:
    return tuple(int(part) for part in version.split("."))


RETRY_DELAYS = (2, 5)


def with_retries(action: Callable[[], T]) -> T:
    """Run a registry network call, retrying transient failures.

    The first post-merge build failed the whole gate on a single 30 s
    ``The read operation timed out``. Three attempts with a short backoff
    absorb a registry blip without weakening the check: the error still
    propagates once every attempt has failed.
    """
    for attempt in range(len(RETRY_DELAYS) + 1):
        try:
            return action()
        except (urllib.error.URLError, HTTPException, OSError) as error:
            if attempt == len(RETRY_DELAYS):
                raise
            delay = RETRY_DELAYS[attempt]
            print(
                f"registry request failed ({error}); retrying in {delay}s",
                file=sys.stderr,
            )
            time.sleep(delay)
    raise AssertionError("unreachable")


def request(url: str, *, accept: str | None = None) -> urllib.response.addinfourl:
    headers = {"User-Agent": "runner-health"}
    if accept:
        headers["Accept"] = accept
    req = urllib.request.Request(url, headers=headers)
    return urllib.request.urlopen(req, timeout=30)


def registry_token() -> str:
    url = (
        f"https://{REGISTRY}/token"
        f"?scope=repository:{IMAGE}:pull&service={REGISTRY}"
    )

    def action() -> str:
        with request(url) as response:
            return json.load(response)["token"]

    return with_retries(action)


def published_versions(token: str) -> set[str]:
    """All strict-semver tags, following registry pagination."""
    versions: set[str] = set()
    url: str | None = f"https://{REGISTRY}/v2/{IMAGE}/tags/list"
    while url:

        def action(current: str = url) -> tuple[list[str], str]:
            req = urllib.request.Request(
                current, headers={"Authorization": f"Bearer {token}"}
            )
            with urllib.request.urlopen(req, timeout=30) as response:
                tags = [
                    tag
                    for tag in json.load(response).get("tags") or []
                    if VERSION_RE.match(tag)
                ]
                return tags, response.headers.get("Link", "")

        tags, link = with_retries(action)
        versions.update(tags)
        match = re.search(r'<([^>]+)>;\s*rel="next"', link)
        url = match.group(1) if match else None
    return versions


def index_digest(token: str, version: str) -> str:
    url = f"https://{REGISTRY}/v2/{IMAGE}/manifests/{version}"

    def action() -> str:
        req = urllib.request.Request(
            url,
            method="HEAD",
            headers={"Authorization": f"Bearer {token}", "Accept": MANIFEST_ACCEPT},
        )
        with urllib.request.urlopen(req, timeout=30) as response:
            return response.headers["Docker-Content-Digest"].removeprefix("sha256:")

    return with_retries(action)


def fail(message: str) -> int:
    print(f"::error::{message}")
    print(message, file=sys.stderr)
    return 1


def main() -> int:
    match = PIN_RE.search(VERSIONS_ENV.read_text(encoding="utf-8"))
    if not match:
        return fail(
            "could not find the actions-runner image pin in "
            "shared/versions.env (expected "
            "RUNNER_AGENT_IMAGE=ghcr.io/actions/actions-runner:X.Y.Z@sha256:...)"
        )
    pinned, digest = match.group("version"), match.group("digest")

    try:
        token = registry_token()
        versions = published_versions(token)
    except (urllib.error.URLError, OSError, KeyError) as error:
        return fail(f"could not query published runner agent versions: {error}")

    if not versions:
        return fail(f"registry returned no version tags for {REGISTRY}/{IMAGE}")

    latest = max(versions, key=version_key)
    if pinned not in versions:
        return fail(f"pinned actions-runner {pinned} is not a published tag (latest: {latest})")
    if version_key(pinned) < version_key(latest):
        return fail(
            f"pinned actions-runner {pinned} is behind latest {latest}. "
            "GitHub deprecates stale agents and stops sending jobs, which silently "
            "kills the whole self-hosted pool. Bump the tag@sha256: pin in "
            "shared/versions.env."
        )

    try:
        real_digest = index_digest(token, pinned)
    except (urllib.error.URLError, OSError, KeyError) as error:
        return fail(f"could not read the image digest for {pinned}: {error}")
    if real_digest != digest:
        return fail(
            f"pinned digest for actions-runner {pinned} is wrong: "
            f"versions.env has sha256:{digest}, registry has sha256:{real_digest}. "
            "A mismatched tag@sha256: pin can keep running the old agent."
        )

    print(f"Runner agent pin is current and correct ({pinned}@sha256:{digest[:12]}).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
