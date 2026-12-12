# Bar Assistant — Home Assistant add-on repository

A Home Assistant add-on that bundles [Bar Assistant](https://barassistant.app)
(API + the Salt Rim web client) together with its Meilisearch search engine into a
single, s6-supervised image served on one port.

## Installation

1. In Home Assistant go to **Settings → Add-ons → Add-on Store**.
2. Click the **⋮** menu (top right) → **Repositories**.
3. Add this repository URL:

   ```
   https://github.com/dvvarf/home-bar-assistant
   ```

4. Find **Bar Assistant** in the store, install it, then set the
   `BASE_URL` option to your host (see the add-on
   **Documentation** tab) and start it.

[![Open your Home Assistant instance and show the add add-on repository dialog.](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fdvvarf%2Fhome-bar-assistant)

## What's in here

| Path | Purpose |
| --- | --- |
| `repository.yaml` | Add-on store manifest for this repository. |
| `bar-assistant/` | The add-on (Dockerfile, config, docs). |
| `.github/workflows/` | Lint, CI build + smoke test, and GHCR publish. |
| `renovate.json` | Automated upstream/dependency update PRs. |

Pre-built images are published to GHCR
(`ghcr.io/dvvarf/ha-bar-assistant-app`, a multi-arch manifest) on each release tag, so Home
Assistant pulls a ready-made image instead of building locally.

## Development

```bash
# Build + boot smoke test (matches what CI runs)
cd bar-assistant && docker build -t ha-bar-assistant:test .
IMAGE=ha-bar-assistant:test ./tests/smoke.sh

# Verify the version coupling (config.yaml / Dockerfile LABEL / upstream tags)
bash scripts/check-version-sync.sh
```

### Branches and releases

Home Assistant's add-on store follows **`main`** and offers an update as soon as
`version:` in `bar-assistant/config.yaml` changes there. So `main` holds only
released versions, and nobody pushes or merges into it:

- **`dev`** is where work happens. Open PRs against `dev` (Renovate does too).
  The bump-version workflow bumps the packaging revision inside those PRs.
- **Releasing:** publish a GitHub Release whose tag is `v<version>` (matching
  `config.yaml`) and whose target is `dev`. `publish.yaml` builds and pushes the
  images, then fast-forwards `main` to the released commit. Only then does Home
  Assistant see the new version, so it never offers one whose image is missing.

`main` is protected so that only the support App (used by `publish.yaml`) can
update it.
