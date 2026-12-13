# Recyclarr

Recyclarr syncs Radarr and Sonarr custom formats, quality profiles, and quality
definitions from `docker/recyclarr/recyclarr.yml`. Don't edit them in the app
UIs. Recyclarr 9 runs as a server in the `recyclarr` Portainer stack and reaches
both apps on the `proxy` network.

## What Recyclarr manages

- **Quality profiles** come from TRaSH Guides by `trash_id`: Radarr
  `WEB 1080p` and Sonarr `WEB-1080p`. `recyclarr.yml` lists only the overrides:
  - Dual Audio profiles merge `Bluray-1080p` into the 1080p cutoff group so
    Radarr and Sonarr compare custom format scores across Bluray and WEB.
  - Sonarr `WEB-1080p` keeps legacy `Bluray-1080p`, `HDTV-1080p`, and `720p`
    fallbacks so existing episodes aren't queued for re-download.
- **Scores**: `reset_unmatched_scores` is on for every managed profile. A
  score set in the UI for an unlisted format resets to 0 at the next sync.
- **Custom formats** come from the guide plus two local formats in
  `docker/recyclarr/custom-formats/`. `local-dual-audio-original-english-*`
  applies only to non-English profiles so English titles don't prefer foreign
  dubs.
- `delete_old_custom_formats` is `false` so zero-scored streaming-service
  formats keep printing naming tags such as `[AMZN]`.

## What stays manual

- Media naming. Syncing it would rename the whole library.
- Delay profiles, indexers, download clients, and root folders.
- Lidarr. Recyclarr supports only Radarr and Sonarr.

## Deploy Recyclarr

In Portainer, set the stack as follows:

- Turn on **Enable relative path volumes**, with **Local filesystem path** set
  to `/srv/portainer`.
- Turn off **Force redeployment**.
- Keep Git polling or the webhook on.
- Set `TZ`, `RADARR_API_KEY`, `SONARR_API_KEY`, and `RECYCLARR_API_KEY` in the
  stack environment. `RECYCLARR_API_KEY` needs at least 32 characters.

Compose mounts Portainer's stable `stacks` directory read-only at
`/portainer-stacks`. `RECYCLARR_CONFIG_DIR` points through it to the current
checkout. The `recyclarr-data` volume at `/config` holds the cache, logs, and
state. Don't publish the Recyclarr port. If you rename the stack or change
Portainer's unpacker path, update the Compose paths first.

## Sync changes

Recyclarr syncs daily at 04:00 in the stack time zone. It reloads profile edits
within a minute after Portainer pulls them. Restart the container after you
change `settings.yml`.

After you edit a profile, wait a minute, then preview the sync for both apps:

```sh
docker exec recyclarr recyclarr sync --preview
```

`--preview` reads both APIs and changes nothing. Check each app's changes before
the next scheduled sync.
