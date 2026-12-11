# Media metadata

These settings live in the apps, not in Git. This page records the
intended state.

## Radarr and Sonarr

- Name folders with the provider ID: `{tmdb-…}` for movies and `{tvdb-…}` for
  series.
- Write Kodi (XBMC) / Emby NFO files with metadata on and images off.
- Add Connect notifications to Plex and Jellyfin with **Update Library** on for
  import, upgrade, rename, and delete. NFS doesn't send file change events, so
  these notifications trigger the rescans.

## Jellyfin

| Library | Path | Metadata |
| --- | --- | --- |
| Movies | `/data/media/movies` | NFO, then TheMovieDb and OMDb |
| TV | `/data/media/tv` | NFO, then TheTVDB, TheMovieDb, and OMDb |
| YouTube | `/data/media/youtube/shows` | NFO only |
| Music | `/data/music` | MusicBrainz and TheAudioDB |

Keep internet providers off for YouTube, or they match channels to unrelated
series. If episode titles are missing, refresh the series with
**Replace all metadata**.

Jellyfin mounts `/data/media` read-write so that clients can delete items.
Before you delete an item in Jellyfin, unmonitor it in Sonarr or Radarr, or it
downloads again. Keep `/data/music` read-only, and don't nest bind mounts
inside it.

## Plex

| Section | Agent | Notes |
| --- | --- | --- |
| Movies | Plex Movie | Reads `{tmdb-…}` from folder names |
| TV | Plex TV Series | Aired order |
| YouTube | Plex NFO Series | Hidden |
| Music | Plex Music | Hidden |

The YouTube section must use the NFO agent. If you change a section's agent, you
must delete the section and create it again.

## Replace a corrupt file

Radarr and Sonarr check only file headers on import. To replace a file that
fails to play:

1. Delete the file in Radarr or Sonarr.
1. In **History**, mark the grab as failed to block the release.
1. Search again, then play the new file through to the end.
