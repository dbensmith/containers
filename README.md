# containers

Public container image monorepo built and published to GitHub Container Registry (GHCR) via GitHub Actions and maintained with Renovate.

## Published Images

| App directory | Image | Description |
| --- | --- | --- |
| `apps/actions-runner` | `ghcr.io/dbensmith/actions-runner` | Rootless ephemeral GitHub Actions runner (Ubuntu 26.04, pinned `actions-runner`, `uv`, `gh`, `op`, non-root `runner` user, no `sudo`). |
| `apps/paseo-with-agents` | `ghcr.io/dbensmith/paseo-with-agents` | Hardened Paseo daemon image (`ghcr.io/getpaseo/paseo`) with `claude`, `opencode`, `omp`, `agy`, `gsd-core`, `apm`, `bun`, `gh`, `uv`, `op`, SSH signing support, and pre-seeded `zeeq-ai/paseo-profiles`. |

## Repository Layout

```text
.github/workflows/
  build-images.yml       # Change-detected matrix build, test, credential scan, GHCR push
  ghcr-cleanup.yml       # Weekly 90-day retention pruning (keeps latest + 5 newest)
apps/
  actions-runner/        # Dockerfile, entrypoint.sh, test.sh
  paseo-with-agents/     # Dockerfile, entrypoint-seed.sh, test.sh
scripts/
  build.sh               # Local build helper sourcing shared/versions.env
shared/
  versions.env           # Single source of truth for tool, plugin, and image pins
  install-1password-cli.sh
  install-bun.sh
  install-gh.sh
  check-runner-agent.py  # Freshness gate for ghcr.io/actions/actions-runner pin
  verify-no-credentials.sh
renovate.json
```

## Local Build and Test

`scripts/build.sh` sources `shared/versions.env` and builds with the repository root as context (supports `docker` or `podman`; override with `CONTAINER_ENGINE=podman`).

```bash
# Paseo image
./scripts/build.sh paseo-with-agents paseo-with-agents:test
./apps/paseo-with-agents/test.sh paseo-with-agents:test
./shared/verify-no-credentials.sh paseo-with-agents:test

# Actions runner image
python3 shared/check-runner-agent.py
./scripts/build.sh actions-runner actions-runner:test
./apps/actions-runner/test.sh actions-runner:test
./shared/verify-no-credentials.sh actions-runner:test
```

## Deploying `paseo-with-agents` with Docker Compose

```yaml
services:
  paseo:
    image: ghcr.io/dbensmith/paseo-with-agents:latest
    container_name: paseo
    restart: unless-stopped
    ports:
      - "6767:6767"
    environment:
      PASEO_PASSWORD: "${PASEO_PASSWORD}"
    volumes:
      - paseo-home:/home/paseo
      - /path/to/repos:/workspace
    tmpfs:
      - /tmp:size=2g,mode=1777

volumes:
  paseo-home:
```

On first boot with an empty `/home/paseo` mount, `entrypoint-seed.sh` copies `/etc/paseo-seed/.paseo/plugins` into `/home/paseo/.paseo/plugins`, merges `pluginsEnabled` and missing `plugins` entries into `/home/paseo/.paseo/config.json` without overwriting existing user configuration, fixes ownership to `paseo:paseo` (`1000:1000`), and chains into `/usr/local/bin/paseo-docker-entrypoint`.

### One-Time Interactive Authentication

Run these commands once against the running container to persist CLI credentials inside `/home/paseo`:

```bash
# Claude Code
docker exec -it --user paseo paseo claude

# OpenCode
docker exec -it --user paseo paseo opencode auth login

# Antigravity CLI
docker exec -it --user paseo paseo agy

# Oh My Pi
docker exec -it --user paseo paseo omp

# GitHub CLI (required for zeeq-ai/paseo-profiles Gist features)
docker exec -it --user paseo paseo gh auth login
```

## Automation Notes

- **GHCR package permissions**: Existing user-owned packages (`actions-runner`, `paseo-with-agents`) must grant `dbensmith/containers` Write access in each package's GitHub Settings under **Manage Actions access** before CI pushes succeed.
- **Retention cleanup**: `ghcr-cleanup.yml` requires a repository secret `GHCR_CLEANUP_TOKEN` (classic PAT with `read:packages` and `delete:packages`). `GITHUB_TOKEN` cannot delete versions of user-owned GHCR packages.
- **Renovate**: All tool versions, `tag@sha256` image digests, and the `zeeq-ai/paseo-profiles` commit SHA live in `shared/versions.env`. Future apps under `apps/<name>/Dockerfile` can also use inline `# renovate:` comments above `ARG *_VERSION=...`.
