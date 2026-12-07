# Docker hardening policy

`tests/docker-hardening.sh` enforces this policy in CI. If you change an
exception, update the test and this page together.

## Defaults

Every container sets:

```yaml
security_opt:
  - no-new-privileges:true
cap_drop:
  - ALL
```

Add a capability back only for a tested need. Device mappings such as
`/dev/dri` aren't capabilities and need their own checks.

## Allowed capabilities

These services may add `CHOWN`, `SETUID`, `SETGID`, `DAC_OVERRIDE`, `FOWNER`,
and `KILL` for root-run entrypoints:

- `arrs`: `radarr`, `sonarr`, `lidarr`, `prowlarr`
- `downloads`: `qbittorrent`, `sabnzbd`
- `immich`: `redis`, `database`
- `miniflux`: `miniflux-db`
- `nextcloud`: `nextcloud`, `nextcloud-cron`, `nextcloud-postgres`, `nextcloud-redis`
- `plex`: `plex`, `tautulli`
- `wallabag`: `wallabag`, `db`, `redis`

Other additions:

- `NET_BIND_SERVICE`: `audiobookshelf`, `wallabag`
- `SETPCAP`: `nextcloud-redis`

## Exceptions

| Service | Exception | Reason |
| --- | --- | --- |
| `traefik` | No `cap_drop: ALL` | Binds ports 80 and 443 |
| `portainer` | No `cap_drop: ALL` | Reaches the Docker socket directly |
| `pocket-id` | No `cap_drop: ALL` | Its entrypoint drops privileges itself |
| `immich-ml` | No `cap_drop: ALL` | Its health check fails |
| `nextcloud-office` | No `no-new-privileges`; Docker defaults plus `MKNOD` | Collabora's `coolforkit-caps` needs them |

Only Portainer mounts the Docker socket. Traefik uses the read-only socket
proxy, which denies `POST`.

## Verify an image change

Redeploy one stack at a time, then check the following:

1. `docker inspect` shows the intended `security_opt`, `cap_drop`, and
   `cap_add`.
1. Health and restart counts are stable, and the logs show no permission
   errors.
1. The HTTPS route and the main read and write path work.
1. GPU services complete a hardware transcode.
1. Root-run images start on an empty, throwaway volume.
