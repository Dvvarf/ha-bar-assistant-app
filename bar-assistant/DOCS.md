# Bar Assistant add-on — Documentation

This add-on runs three services in one image, supervised by s6-overlay, behind a
single published port (**2118**):

| Path | Service |
| --- | --- |
| `/` | Salt Rim web client (the UI) |
| `/bar/` | Bar Assistant API (Laravel) |
| `/search/` | Meilisearch |

The API and Meilisearch are not published directly; they are reached through the
`/bar/` and `/search/` sub-paths of the same port (same-origin, so no CORS).

## Configuration

| Option | Default | Notes |
| --- | --- | --- |
| `MEILI_MASTER_KEY` | _(empty)_ | **Required — set before starting.** Min 16 bytes. The add-on will not start until you set it. Also used as the API↔search key internally. |
| `BASE_URL` | `http://homeassistant.local:2118` | Browser-facing address of the add-on, as `protocol://host:port` with **no path**. Must be reachable from your browser. |
| `ALLOW_REGISTRATION` | `true` | Allow new user sign-ups. Set `false` after creating your account. |

`BASE_URL` is consumed **by the browser** (Salt Rim calls the API and search
engine directly), so it must be an absolute address that resolves from your
device with the real host and the effective port. The add-on adds the API
(`/bar`) and search (`/search`) paths for you. If you remap port 2118 in the
**Network** tab, update `BASE_URL` to match.

> **Restart after changing options.** Some values are baked at boot; a restart
> guarantees the API, search key, and URLs line up.

### Optional options

Everything below is **optional** and hidden until you expand **Show unused
optional configuration options** in the add-on Configuration tab. Leave them
untouched to keep Bar Assistant's defaults.

**General**

| Option | Default | Notes |
| --- | --- | --- |
| `APP_NAME` | `Bar Assistant` | Display name used by the API. |
| `LOG_LEVEL` | `warning` | `debug`/`info`/`notice`/`warning`/`error`/`critical`/`alert`/`emergency`. Also sets Meilisearch's verbosity (mapped onto its `OFF`/`ERROR`/`WARN`/`INFO`/`DEBUG`/`TRACE` scale), so the default `warning` keeps Meilisearch's `INFO` chatter out of the log. |
| `ENABLE_FEEDS` | `false` | Enable activity feeds. |
| `SESSION_LIFETIME` | `120` | Session length in minutes. |

**AI / LLM** (`ai` group)

Pick one provider; the single API key/URL is routed to it automatically.

| Option | Notes |
| --- | --- |
| `provider` | `openai`, `anthropic`, `ollama`, `mistral`, `groq`, `xai`, `gemini`, `deepseek`, `openrouter`. |
| `model` | Model id for the chosen provider. |
| `api_key` | API key for the chosen provider (not needed for `ollama`). |
| `base_url` | Optional custom endpoint (e.g. your Ollama URL, an OpenAI-compatible gateway). Only honored for `openai`, `anthropic`, `gemini` and `ollama`. |
| `timeout` | Request timeout in seconds (default 180). |
| `image_provider` / `image_model` | Optional separate provider/model for image generation. If it differs from `provider`, it reuses the same `api_key`. |

**Redis** (`redis` group)

This image ships **no** Redis. Point these at an *external* Redis (e.g. a
separate add-on) to move cache + sessions off the local filesystem. When `host`
is set, cache and session drivers switch to Redis; the job queue stays `sync`
(this add-on runs no queue worker).

| Option | Default | Notes |
| --- | --- | --- |
| `host` | — | External Redis host. Setting this enables Redis. |
| `port` | `6379` | |
| `password` | — | Optional. |

## Persistence

All state lives under `/data` (the HA-persistent volume):

- Meilisearch database: `/data/meilisearch`
- Bar Assistant SQLite database: `/data/bar-assistant/database.ba3.sqlite`
- Uploads / exports / temp: `/data/bar-assistant/{uploads,exports,temp}`

- Laravel app key: `/data/bar-assistant/app-key` (kept here so logins and
  export download links survive updates and restores)

Known gap: `bar:full-backup` zips are written to the (ephemeral) storage volume
root rather than `/data`; the database and uploads — the important data — are
persisted.

## Backups

The add-on is included in Home Assistant backups (**Settings → System →
Backups**) and keeps running while a backup is taken. A backup holds:

- a consistent copy of the database (users, bars, recipes, inventories),
  taken with SQLite's online backup right before the backup starts, so writes
  in progress can't corrupt it;
- uploaded images and exports;
- the add-on configuration (including `MEILI_MASTER_KEY`) and the app key.

The search index is **not** in the backup: it is rebuilt from the database on
the first start after a restore, so search results may take a moment to appear.

To restore, pick the backup in **Settings → System → Backups** and restore the
Bar Assistant add-on (with or without the rest of Home Assistant). The add-on
starts with the backed-up data; anything created after that backup is replaced.

## Updating

Pre-built images are published to GHCR per release. When a new add-on version is
available, Home Assistant shows **Update** and pulls the matching image — no local
build on your device.

## Troubleshooting

- **Images don't load / 403:** resolved in this image (uploads dir is made
  traversable for the nginx user). If you see it, restart the add-on.
- **Search not working:** confirm `MEILI_MASTER_KEY` is set and you restarted
  after changing it; check `/search/health` returns `{"status":"available"}`.
- **API unreachable from the browser:** verify `BASE_URL` is the real host:port
  (with no path) and is reachable from your device.

For architecture and maintainer notes, see `CLAUDE.md` in this folder.
