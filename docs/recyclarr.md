# Recyclarr

<!-- markdownlint-disable MD013 -->

Recyclarr keeps Radarr and Sonarr custom formats and quality profiles in sync
with `docker/recyclarr/recyclarr.yml` instead of being hand-edited in each
app's UI. The Recyclarr 9 server runs scheduled syncs inside the `recyclarr`
Portainer stack and talks to Radarr and Sonarr over the internal `proxy` network.

## What Recyclarr manages

- **Quality profiles** are guide-backed: `recyclarr.yml` references the TRaSH
  Guides profile by `trash_id` (Radarr `WEB 1080p`, Sonarr `WEB-1080p`) and
  Recyclarr pulls the quality order, cutoff, upgrade settings, scores and the
  guide's default custom format groups (Unwanted Formats, Golden Rule HD,
  Streaming Services) from the guide. Only deliberate deviations are written as
  overrides:
  - `WEB 1080p (Dual Audio)` / `WEB-1080p (Dual Audio)` are named variants of
    the same guide profile for non-English titles, with Bluray-1080p merged
    into the 1080p cutoff group. `recyclarr.yml` explains why.
  - Sonarr `WEB-1080p` keeps the previous guide's fallback qualities
    (Bluray-1080p, HDTV-1080p, 720p) allowed because existing episode files
    use them. Remove that `qualities:` block to adopt the pure guide profile;
    Sonarr will then queue those episodes for upgrade.
  - The stock `Any`, `Any (Dual Audio)`, `HD-1080p` and `HD - 720p/1080p`
    profiles carry only the language guards and the dual-audio bonus.
- **Scores are authoritative.** `reset_unmatched_scores` is enabled on every
  managed profile, so a score set in the UI for a format that is not in
  `recyclarr.yml` is reset to 0 on the next sync.
- **Custom formats** come from the guide's groups plus the `Wrong Language`
  format from the language group (the group's default `Language: Not Original`
  is excluded because it duplicates it). Two bespoke formats,
  `Dual Audio (Original + English)` and `Dual Audio (Release Title)`, are not
  published by TRaSH Guides; their specifications live in
  `docker/recyclarr/custom-formats/{radarr,sonarr}/*.json` and are registered
  as local `resource_providers` in `docker/recyclarr/settings.yml`, so they are
  referenced by a `local-...` trash ID like any guide format.
- **Quality definitions** follow the guide's `movie` and `series` size tables.
  At adoption these matched the live values (the guide's current maximums are
  effectively unlimited).

## What stays manual

- **Media naming**: the live naming formats don't match any TRaSH Guides
  preset and syncing them would rename the whole library. `media_naming` is
  left out so Recyclarr never touches it.
- **Radarr quality profile language** (`Original` on the two WEB 1080p
  profiles) is synced from the guide profile; the stock `Any` profile's
  language stays manual. Language preference is otherwise expressed through
  the custom formats above.
- **Delay profiles, indexers, download clients, and root folders** are
  entirely outside Recyclarr's scope and stay manual in Radarr/Sonarr/Prowlarr.
- **Lidarr** is not supported by Recyclarr at all (confirmed against upstream
  docs: Recyclarr only targets Radarr and Sonarr). Lidarr custom formats and
  quality profiles remain fully manual.
- **Unscored streaming-service formats** in Radarr (AMZN, NF, ...) exist only
  so the file naming format can print them; `delete_old_custom_formats` stays
  `false` so Recyclarr never removes them.

## Deployment

Keep **Enable relative path volumes** on with **Local filesystem path** set to
`/srv/portainer`, and leave Git polling or the webhook enabled. Turn **Force
redeployment** off after confirming the new mount works. Portainer replaces the
checkout on deploy, but Compose leaves an unchanged container running. Direct
binds into the checkout then keep pointing at deleted files or directories.

Instead, Compose mounts the unpacker's stable `stacks` directory read-only at
`/portainer-stacks`. `RECYCLARR_CONFIG_DIR` points through it to
`recyclarr/home-infra/docker/recyclarr`, where Recyclarr finds `recyclarr.yml`,
`settings.yml` and the relative custom-format paths. The existing
`recyclarr-data` volume at `/config` still holds the cache, logs and sync state.

The mount depends on Portainer's unpacker layout and exposes any other Git
checkouts under `stacks` to Recyclarr. Keep secrets out of that directory;
Portainer supplies the timezone, Radarr/Sonarr API keys and the dedicated
`RECYCLARR_API_KEY` (at least 32 characters) via the stack environment. Do not
publish the Recyclarr server port. After changing Portainer's unpacker path or
stack/repository name, update the Compose paths before redeploying.

## Previewing and syncing

Recyclarr syncs daily at 04:00 in the stack timezone. After Portainer checks out
an update, Recyclarr 9 checks for profile YAML edits once a minute and uses the
last validated configuration snapshot. A preview run immediately after an edit
can still use the previous snapshot. Changes to `settings.yml`, including the
schedule or provider definitions, need a server restart; re-cloning the same
settings does not.

After a profile edit, wait for checkout and reload, then preview against both
apps before the next scheduled sync:

```console
docker exec recyclarr recyclarr sync --preview
```

`--preview` reads the Radarr and Sonarr APIs but does not apply changes. After
an unrelated Git update, check that the container ID and start time are unchanged
and the preview still succeeds for both instances.

## First-sync caution

The first sync takes ownership of the profiles and custom formats above.
Preview it first with `sync --preview`; check the per-instance changes before
running `sync`.

Profiles were renamed to the guide names before adoption so Recyclarr updates
them in place instead of creating duplicates. `delete_old_custom_formats:
false` means nothing is ever deleted; formats not listed here are left
untouched apart from their score being reset to 0 on managed profiles.
