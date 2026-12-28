# Recyclarr

Recyclarr syncs Radarr and Sonarr custom formats, quality profiles, and quality
definitions from `kubernetes/apps/recyclarr/config/recyclarr.yml`. Don't edit them
in the app UIs. Recyclarr 9 runs as a server in the `arrs` namespace and reaches
both apps by their Service names.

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
  `kubernetes/apps/recyclarr/config/`. `local-dual-audio-original-english-*`
  applies only to non-English profiles so English titles don't prefer foreign
  dubs.
- `delete_old_custom_formats` is `false` so zero-scored streaming-service
  formats keep printing naming tags such as `[AMZN]`.

## What stays manual

- Media naming. Syncing it would rename the whole library.
- Delay profiles, indexers, download clients, and root folders.
- Lidarr. Recyclarr supports only Radarr and Sonarr.

## Sync changes

Flux applies the files in `kubernetes/apps/recyclarr/config/` as a ConfigMap. After
an edit is applied, restart Recyclarr so that it reads the new files, then preview
the sync for both apps:

```sh
kubectl -n arrs delete pod -l app.kubernetes.io/instance=recyclarr
kubectl -n arrs rollout status deploy/recyclarr
kubectl -n arrs exec deploy/recyclarr -c app -- recyclarr sync --preview
```

`--preview` reads both APIs and changes nothing. Check each app's changes before
the next scheduled sync, which runs daily at 04:00.
