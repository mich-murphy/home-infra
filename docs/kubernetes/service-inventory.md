# Service inventory and one-to-one test plan

<!-- markdownlint-disable MD013 -->

Owner: W2. Read-only survey of the docker-host on 2026-12-03. Compose in Git is the intent; the running containers are the truth. Where they differ the entry says so. Every value marked "live" came from `docker inspect`, `docker top`, `docker stats --no-stream`, `du`, `stat`, `findmnt`, `ss`, `iptables -S` or `psql`/`mariadb`/`occ` read queries over SSH. No secret value is recorded; variables are listed by name only.

**Count: 34 running containers in 14 Compose projects** (`docker ps -q | wc -l` = 34; `docker compose ls` = 14 projects). All 34 are in Git. 33 distinct pinned image digests (`nextcloud` and `nextcloud-cron` share one).

The versions and image pins below record the survey on 2026-12-03. Use the current Compose and Kubernetes manifests for deployment pins.

## Findings that apply to every service

| Topic | Fact | Evidence |
| --- | --- | --- |
| Pinned vs running image | Identical for all 34. Every running `RepoDigests` entry matches the Compose `@sha256`. Portainer runs the `lts` tag at the pinned digest. Nextcloud also carries a second, older digest in its repo list (same image ID, harmless) | `docker image inspect` per container |
| Architectures | Every pinned image has a `linux/arm64` variant. **No image lacks arm64.** The live host runs all as `amd64`. Hardware transcode and ML on the iGPU cannot be tested on the arm64 laptop | `docker buildx imagetools inspect <image>@<digest>` for all 33 digests |
| Timezone | Host is UTC (`/etc/localtime` -> `Etc/UTC`). `TZ` value comes from the Portainer stack environment (value not read) | `readlink -f /etc/localtime` |
| Default healthcheck timing | `interval 30s, timeout 5s, retries 3, start_period 30s` unless a row says otherwise | `docker inspect` `.Config.Healthcheck` |
| Restart counts | 0 for every container | `.RestartCount` |
| Named volumes | 34 volumes exist; 3 unattached anonymous volumes (4 KiB; a fourth is immich's `/data`) and `miniflux-db` (99 MB, owner 70:70, the pre-v19 Postgres data, unused) are leftovers, not attached to any container | `docker volume ls`, `du` |
| Docker network `proxy` | `172.20.1.0/24`, non-internal. All web containers sit on it. Traefik trusts this range as "internal application calls" | `docker network inspect proxy` |

## 1. Per-container inventory

Columns used in the tables: **RT** = effective runtime UID:GID of the main process (`docker top <c> -o uid,gid`). "root->drop" means the entrypoint starts as root and drops privileges (s6/LinuxServer style). **Caps** = `cap_drop ALL` plus the listed `cap_add`; `C6` = CHOWN, DAC_OVERRIDE, FOWNER, KILL, SETGID, SETUID. All containers have `no-new-privileges:true` unless stated. None is privileged. None has `init: true` except seerr. None has a read-only root except docker-socket-proxy and recyclarr. Memory = `docker stats --no-stream`.

### Project `init` (4 containers; Ansible-owned, `/srv/init`, not Portainer)

All four are **dropped in the Kubernetes design** (brief: Traefik replaced by Gateway, socket proxy and Portainer dropped). Pocket-ID is migrated.

| Container | Image (pinned = running) | RT | Caps / security | Mem | Notes |
| --- | --- | --- | --- | --- | --- |
| traefik | `traefik:v3.8.0@sha256:00c97349...` | root (0:0) | no cap_drop, no-new-privs | 51 MiB | Ports 80, 443 published. Mounts `traefik-data` (acme.json, 20 KiB) and `/srv/init/traefik*.yml` read-only. Env names: `CF_DNS_API_TOKEN`, `CF_API_EMAIL` |
| docker-socket-proxy | `ghcr.io/tecnativa/docker-socket-proxy:v0.5.0@sha256:1f5038b5...` | root | cap_drop ALL, read-only root, tmpfs `/tmp` `/run` | 11 MiB | Network `docker-socket-proxy` (internal). Healthcheck `wget -q --spider http://127.0.0.1:2375/version` |
| portainer | `portainer/portainer-ee:lts@sha256:273e2d4c...` | root | no cap_drop, no-new-privs. No healthcheck | 175 MiB | Host `/run` bound read-only non-recursive at `/var/run`. Publishes 9443 (escape hatch). `portainer-data` 22 MiB holds stack env values (secrets) |
| pocket-id | `ghcr.io/pocket-id/pocket-id:v2.19.3@sha256:189e03bb...` | 1000:1000 (starts root, drops via PUID/PGID) | **no cap_drop** (documented exception: entrypoint fails without them) | 47 MiB | See below |

#### pocket-id (migrate)

| Item | Detail |
| --- | --- |
| Env, plain | `APP_URL=https://pocket-id.local.elmurphy.com`, `TRUST_PROXY=true`, `PUID=1000`, `PGID=1000`, `ANALYTICS_DISABLED=true` |
| Env, secret | `ENCRYPTION_KEY` (host file `/etc/pocket-id/encryption-key`, mode 600, 65 bytes; copied into `/srv/init/.env` by Ansible), `MAXMIND_LICENSE_KEY` (Ansible vault -> `/srv/init/.env`) |
| Volume | `pocketid-data` -> `/app/data`, 54 MiB, owner 1000:1000. Contains `pocket-id.db` (SQLite, WAL mode, 557 KB + 4 MB WAL) and uploads/keys |
| State copy | SQLite WAL: do not copy live files. Stop-free option: `docker exec pocket-id sqlite3` is not available (distroless-style image, unverified); use a filesystem snapshot of the volume taken while the container is paused, or copy `pocket-id.db` plus `-wal` together. The ENCRYPTION_KEY must be the same value or stored secrets (signing keys, passkey metadata) become unreadable |
| Network | Container port 1411, not published. Networks: `proxy` (172.20.1.9). Outbound: MaxMind download (internet) for GeoIP, optional |
| Ingress | `pocket-id.local.elmurphy.com`, websecure, middleware `kds-media-only` (allow MGMT 10.77.1.0/24, DFLT 10.77.30.0/24, Tailscale 100.64.0.0/10, proxy net 172.20.1.0/24), service port 1411. Traefik aliases this hostname on `proxy` so Portainer and other server-side OIDC callers resolve it to Traefik inside Docker |
| Public-hostname callers | OIDC issuer `https://pocket-id.local.elmurphy.com` used by Portainer (dropped), Beszel (`DISABLE_PASSWORD_AUTH=true`), and likely Immich/Nextcloud/others configured in-app (unverified: client lists live in the DB) |
| Healthcheck | `wget --quiet --tries=1 --spider http://localhost:1411/healthz`, interval 1m30s, timeout 5s, retries 2, start 10s |
| Parallel-run hazard | Same issuer URL and keys. A copy is safe only if reached through the test gateway address, with a different `APP_URL` only if you accept that issued tokens will carry the wrong `iss`. Guard: no internet egress except (optionally) MaxMind; never point real clients at it |
| Tests | (1) `curl -fsS https://<test-host>/.well-known/openid-configuration` returns JSON whose `issuer` equals `https://pocket-id.local.elmurphy.com` and the same `jwks_uri` keys (compare `curl .../.well-known/jwks.json` bodies, expect identical `kid`s). (2) `/healthz` 200. (3) Row counts of users, groups, OIDC clients and passkey credentials equal between original and copy (SQLite `select count(*)` on a copied DB). (4) Using an admin API key (name only: Pocket-ID API key, generated in the app), `GET /api/users` count equal. (5) **Human:** passkey login on the copy (WebAuthn is bound to the RP ID hostname, so only valid on the real hostname) and one OIDC round trip from a test client |

### Project `arrs` (4 containers)

| Container | Image tag (pinned = running) | RT | Caps | Volumes | Mem |
| --- | --- | --- | --- | --- | --- |
| radarr | `linuxserver/radarr:7.0.3.10918-ls329@sha256:77dff080...` | root->drop to 1215:1215 (s6) | C6 | `radarr-data:/config` 540 MiB (1215:1215); `/mnt/data` -> `/data` rw | 333 MiB (CPU 100% at sample) |
| sonarr | `linuxserver/sonarr:4.0.20.3014-ls7@sha256:5c943771...` | root->1215 | C6 | `sonarr-data:/config` 352 MiB; `/mnt/data` -> `/data` rw | 150 MiB |
| lidarr | `linuxserver/lidarr:3.1.6.5079-ls50@sha256:c4285344...` | root->1215 | C6 | `lidarr-data:/config` 3.1 GiB; `/mnt/data` -> `/data` rw; `/mnt/music` -> `/music` rw | 207 MiB |
| prowlarr | `linuxserver/prowlarr:3.1.0.5799-ls171@sha256:5411875d...` | root->1215 | C6 | `prowlarr-data:/config` 127 MiB | 129 MiB |

Common: env plain `PUID=1215`, `PGID=1215`, `TZ`. Image-baked env also includes `XDG_CONFIG_HOME` and `S6_*`. No secret variables in Compose; **each app generates its own API key** inside `config.xml` in the volume (name: `ApiKey`; never read). Port 7878/8989/8686/9696 respectively, not published. Network `proxy` only. Healthcheck `curl -fsS http://127.0.0.1:<port>/ping`, default timing. Memory limit none.

| Item | Detail |
| --- | --- |
| Ingress | `radarr|sonarr|lidarr|prowlarr.local.elmurphy.com`, websecure, `kds-media-only`, service ports 7878, 8989, 8686, 9696 |
| State | SQLite WAL (`radarr.db`, `sonarr.db`, `lidarr.db`, `prowlarr.db`, plus `logs.db`). Each app has Backup (Settings > System > Backup, zip of DB and `config.xml`) and API `POST /api/v3/system/backup` (v1 for lidarr/prowlarr), which writes a zip under `/config/Backups`. Prefer that, or copy DB+`-wal` with the app stopped. Never copy the `.db` alone while running |
| Calls other containers | Sonarr/Radarr -> `qbittorrent:8080`, `sabnzbd:8080` (download clients, hostnames set in app DB), `prowlarr:9696`, `plex:32400`, `jellyfin:8096` (Connect notifications); Prowlarr -> `radarr:7878`, `sonarr:8989`, `lidarr:8686` (app sync), `qbittorrent`, `sabnzbd`. **These Docker hostnames are stored in the databases; Kubernetes Service names must match (`radarr`, `sonarr`, `lidarr`, `prowlarr`, `qbittorrent`, `sabnzbd`, `plex`, `jellyfin`)** or the copied DBs must be edited. Recyclarr calls Radarr/Sonarr by the same names (unverified from DB; docs/recyclarr.md says "over the internal proxy network") |
| Internet | Indexers via Prowlarr, TMDB/TVDB/Skyhook metadata, MusicBrainz (Lidarr), GitHub update checks, trackers/usenet providers through the clients |
| Media paths | `/data/media/movies`, `/data/media/tv` (Radarr/Sonarr root folders), `/data/torrents`, `/data/usenet`: one NFS export `slow/media` at `/data` so hardlinks and atomic moves work between torrents and media. **Must stay a single mount**, as in Compose |
| Parallel-run hazard | A second copy grabs, renames and imports on the same library, sends add/search requests to indexers and can talk to the real download clients if the DB Service names resolve. Guards: deny egress except nothing (test with DB copies only), mount `/data` read-only for the copy, disable RSS sync and set all indexers/download clients disabled before first start (start with a pre-edited DB), or scale Prowlarr to zero. Lidarr also has `/music` rw |
| Tests (each app) | (1) `curl -fsS -H "X-Api-Key: $KEY" http://<svc>:<port>/api/v3/system/status` returns `version` equal to the pinned version (lidarr/prowlarr: `/api/v1`). (2) `/api/v3/movie` (radarr) / `/api/v3/series` (sonarr) / `/api/v1/artist` (lidarr) / `/api/v1/indexer` (prowlarr): item count equals the original (jq `length`). (3) `/api/v3/rootfolder` shows the same paths with `accessible: true` and the same `freeSpace` order of magnitude. (4) `/api/v3/health` returns no new errors versus the original. (5) `/api/v3/qualityprofile` names and `/api/v3/customformat` count equal (Recyclarr-managed). (6) Do **not** run Search or Test download client on the copy while the original is live; Test indexer in Prowlarr is also off-limits. All checks automated |

### Project `downloads` (3 containers)

| Container | Image (pinned = running) | RT | Caps / limits | Volumes | Mem |
| --- | --- | --- | --- | --- | --- |
| qbittorrent | `lscr.io/linuxserver/qbittorrent:5.2.4_v2.0.15-ls481@sha256:1ea87364...` | root->1215 | C6; **mem 1 GiB, memswap 1 GiB** | `qbittorrent-data:/config` 37 MiB; `/mnt/data/torrents` -> `/data/torrents` rw | 172 MiB / 1 GiB |
| qbitwebui | `ghcr.io/mkbula/qbitwebui:2.45.0@sha256:16902a91...` | root (0:0; bun) | cap_drop ALL, no adds | `qbitwebui-data:/data` 8.7 MiB (root); `/mnt/data/torrents` -> `/data/torrents` rw | 22 MiB |
| sabnzbd | `ghcr.io/linuxserver/sabnzbd:5.1.3-ls283@sha256:cc7abeea...` | root->1215 | C6; **mem 3 GiB, memswap 6 GiB (Docker default doubling)** | `sabnzbd-data:/config` 277 MiB; `/mnt/data/usenet` -> `/data/usenet` rw | 95 MiB / 3 GiB |

| Item | Detail |
| --- | --- |
| Env plain | qbittorrent `WEBUI_PORT=8080`, `TORRENTING_PORT=25565`, `PUID/PGID=1215`, `TZ`; qbitwebui `DOWNLOADS_PATH=/data/torrents`, `DISABLE_REGISTRATION=true` |
| Env secret | qbitwebui `ENCRYPTION_KEY` (Portainer stack env). qBittorrent and SABnzbd credentials, Usenet provider logins, tracker passkeys, MAM session cookie are **inside the config volumes** (`qBittorrent.conf`, `sabnzbd.ini`, torrent files), generated or entered in-app |
| Ports | qbittorrent publishes **25565/tcp and 25565/udp** (peers; allowed in `DOCKER-USER`). Web UI 8080 not published. qbitwebui 3000, sabnzbd 8080 not published. Network `proxy` |
| Ingress | `qbittorrent|qbitwebui|sabnzbd.local.elmurphy.com`, `kds-media-only`, ports 8080, 3000, 8080. SABnzbd needs the hostname in `host_whitelist` in `sabnzbd.ini` (Compose comment) or it returns an error page. qBittorrent has its own host-header validation too (unverified) |
| Calls | qbitwebui -> `qbittorrent:8080` (credentials stored encrypted in its DB with `ENCRYPTION_KEY`). Arr apps call both clients |
| State | qBittorrent: `BT_backup` fastresume files + `qBittorrent.conf` in `/config`; copy with the app stopped (or paused with all torrents stopped). SABnzbd: `sabnzbd.ini`, `admin/history1.db` (SQLite, 6.7 MB), queue pickles; copy stopped. qbitwebui: `qbitwebui.db` + WAL; salt file must travel with it. Large in-flight data in `/data/torrents` and `/data/usenet` is on NFS |
| Parallel-run hazard | **Highest.** A second qBittorrent with the same tracker passkey and a copied `BT_backup` will announce the same torrents from another IP and can be banned (MAM rule noted in Compose: approved client versions only). A second SABnzbd on the same Usenet account can exceed the connection limit and re-download the queue. Both write to the same `/data/*` folders. Guards: start with all torrents paused (safest: do not copy `BT_backup`, copy only `qBittorrent.conf`; a verified "start paused" setting is an open question), deny all egress (CiliumNetworkPolicy), do not publish 25565, mount `/data/*` as an empty emptyDir for tests, use no real NNTP credentials. qbitwebui is harmless alone but holds the client login |
| Tests | qBittorrent: (1) `curl -fsS http://qbittorrent:8080/` 200 with body marker `qBittorrent`; (2) with login cookie, `/api/v2/app/version` returns `v5.2.4`; (3) `/api/v2/torrents/info` count equals the original **with state `pausedUP/stoppedUP`** only; (4) `/api/v2/app/preferences` `listen_port` = 25565 and `save_path` equal. SABnzbd: (1) `/api?mode=version&output=json` with API key returns `5.1.3`; (2) `mode=queue` slot count equals original (expected 0 when idle); (3) `mode=get_config&section=misc` `complete_dir` equal and `host_whitelist` contains the K8s hostname. qbitwebui: `/` 200 and login through the UI. **Human:** none, but a human must confirm the tracker-ban risk is accepted before any unpaused run |

### Project `plex` (3 containers)

| Container | Image (pinned = running) | RT | Caps / security | Volumes | Mem |
| --- | --- | --- | --- | --- | --- |
| plex | `plexinc/pms-docker:1.43.6.11212-fa660d0cd@sha256:78be67b5...` | root->1000:1000 (s6, `PUID/PGID`) | C6; device `/dev/dri`; **no group_add** (DRM nodes reachable because renderD128 is group 992 and card* group 44; Plex process runs as 1000, which works live: unverified which group grants access) | `plex-data:/config` 7.1 GiB (1000:1000); `plex-transcode:/transcode` (20 KiB); `/mnt/data/media` -> `/data/media` **ro**; `/mnt/music` -> `/data/music` **ro** | 30 MiB (just restarted 10 min before the sample) |
| tautulli | `ghcr.io/linuxserver/tautulli:v2.19.1-ls253@sha256:f7b4f820...` | root->1000 | C6 | `tautulli-data:/config` 425 MiB (1000:1000) | 154 MiB |
| seerr | `ghcr.io/seerr-team/seerr:v3.5.2@sha256:aadee014...` | node (1000:1000) via `init: true` | cap_drop ALL | `seerr-data:/app/config` 5.6 MiB (1000:1000) | 176 MiB |

| Item | Detail |
| --- | --- |
| Env plain | plex `PUID/PGID=1000`, `TZ`, `ADVERTISE_IP=https://plex.local.elmurphy.com:443`; tautulli `PUID/PGID=1000`, `TZ`; seerr `TZ`, `LOG_LEVEL=info` |
| Env secret | plex `PLEX_CLAIM` (Portainer env; one-shot 4-minute token from plex.tv, only used on first start of a fresh config). Plex account token, Tautulli and Seerr API keys, Plex/Radarr/Sonarr keys inside app config |
| Ports | plex: 32400/tcp only via Traefik; DLNA/GDM ports (1900/udp, 32410-32414/udp, 32469/tcp, 8324/tcp) are declared by the image but **not published**. tautulli 8181, seerr 5055. Network `proxy` |
| Ingress | `plex.local.elmurphy.com` -> 32400 with **no `kds-media-only`** (reachable from KDS by design); `tautulli.local...` -> 8181 and `seerr.local...` -> 5055 with `kds-media-only`. Plex needs WebSocket pass-through and large header tolerance. Jellyfin has the same no-middleware property |
| Calls | Tautulli -> `plex:32400` (and plex.tv); Seerr -> `plex:32400`, `radarr:7878`, `sonarr:8989` (hostnames in settings.json), plex.tv for login, TMDB. Plex -> plex.tv (account auth, relay, metadata agents), TMDB/TVDB/MusicBrainz |
| State | Plex: `Library/Application Support/Plex Media Server/Plug-in Support/Databases/com.plexapp.plugins.library.db` (SQLite, large) plus `Preferences.xml` (holds `ProcessedMachineIdentifier`, token; never print). Do not copy live: stop Plex or use "Settings > Troubleshooting > Download database" / the built-in scheduled DB backups in `Databases/`. Tautulli: `tautulli.db` + WAL, built-in backup under `/config/backups` (Settings > Backup). Seerr: `db/db.sqlite3` (also `settings.json`), copy stopped |
| Drift | Compose shows `plex` and `tautulli` with C6 caps; matches live. Plex restarted 10 minutes before the survey (Up 10 min), so its 30 MiB is not steady state. **Hardware transcode needs iGPU**; the Kubernetes node has no iGPU until cutover (brief: iGPU is passed through to VM 102) |
| Parallel-run hazard | Plex: a restored `Preferences.xml` carries the same machine identity and token at plex.tv. Two servers with the same identity fight over the advertised connection (`ADVERTISE_IP`), can unclaim or flip the "server online" address for real clients, and both scan the same library. Tautulli: duplicate history records from the same Plex sessions, duplicate notifications. Seerr: duplicate Radarr/Sonarr requests when approved. Guards: Plex copy with no egress to plex.tv, no `PLEX_CLAIM`, `ADVERTISE_IP` set to the test hostname, libraries mounted ro (already ro), disable scheduled scans and "Scan my library automatically"; Tautulli and Seerr with egress denied and Plex/Arr URLs pointed at the copies or nowhere; Seerr request auto-approval off |
| Tests | Plex: (1) `curl -fsS http://plex:32400/identity` returns XML with `machineIdentifier` equal to the original's (expected identical because state is copied; this is also the hazard) and `version="1.43.6.11212-fa660d0cd"`. (2) With an `X-Plex-Token` (stored in 1Password, not printed): `/library/sections` lists Movies, TV, YouTube, Music (docs/media-metadata.md) with the same keys. (3) For each section `GET /library/sections/<id>/all?X-Plex-Container-Size=0` `totalSize` equals the original. (4) A known movie's `Part file` path under `/data/media/movies/...` exists and `HEAD`/range read of `/library/parts/<id>/file` returns `206`. (5) **Human:** play a title on a TV client and confirm hardware transcode is not required for direct play (iGPU absent on the test cluster). Tautulli: `/api/v2?apikey=...&cmd=get_history` `recordsTotal` equals original; `cmd=status` ok. Seerr: `/api/v1/status` `version` `3.5.2`; `/api/v1/request/count` totals equal; `/api/v1/settings/radarr` lists the same servers |

### Project `jellyfin` (1 container)

| Item | Detail |
| --- | --- |
| Image | `jellyfin/jellyfin:12.4@sha256:fea863d0...`, pinned = running |
| Runtime | `user: 1000:1000` (RT 1000:1000, no root phase), cap_drop ALL, no adds, device `/dev/dri`, `group_add: 992` (render). Not read-only. Mem **522 MiB**, no limit |
| Volumes | `jellyfin-data:/config` 5.2 GiB (top dir mode 777 root; contents `ansible:ansible`; **drift from the original ownership**, runs as 1000, works because the directory is world-writable and files are mode 644/755? unverified); `jellyfin-cache:/cache` 126 MiB; `/mnt/data/media` -> `/data/media` ro; `/mnt/music` -> `/data/music` ro. Compose no longer declares `/transcode` and the live container has none (differs from the stale statement in docs/docker-deployment.md, which says it remains until recreation: live inspect shows no `/transcode`) |
| Env | `JELLYFIN_PublishedServerUrl=https://jellyfin.local.elmurphy.com`. No secrets in env; API keys and users in DB |
| Ports | 8096 **published** (0.0.0.0 and ::), firewalled to tailscale0 only by `DOCKER-USER`; network `proxy` |
| Ingress | `jellyfin.local.elmurphy.com`, no `kds-media-only` (open to KDS), port 8096 |
| Healthcheck | `curl -fsS http://127.0.0.1:8096/health`, default timing |
| State | `data/jellyfin.db` (170 MB SQLite WAL), `library.db` (WAL 128 MB), `playback_reporting.db`, intro-skipper DBs (190 MB cache), plugins (TheTVDB, intro-skipper, streamyfin, playback reporting). Jellyfin keeps its own backups in `data/SQLiteBackups`. Do not copy while running; stop it or copy a SQLiteBackups snapshot plus `plugins/`, `config/`, `metadata/` |
| Calls | Radarr/Sonarr call `jellyfin:8096` (Connect). Jellyfin -> TMDB, OMDb, TheTVDB, MusicBrainz, TheAudioDB. Plugin repos on GitHub |
| Parallel-run hazard | Read-only media and no external identity, so low. Risks: library scans hammer NFS, metadata providers rate-limit, intro-skipper analysis uses CPU. Guard: scheduled tasks off; egress allowed only to metadata providers if refresh is tested |
| Tests | (1) `curl -fsS http://jellyfin:8096/health` returns `Healthy`. (2) `GET /System/Info/Public` `Version` equals original and `ServerName`/`Id` equal. (3) With an API key: `GET /Items/Counts` equals original for movie, series, episode, song counts. (4) `GET /Library/VirtualFolders` returns Movies, TV, YouTube, Music with the paths in docs/media-metadata.md. (5) `GET /Users` same user names; (6) **Human:** play a movie on a TV; hardware transcode needs the iGPU and cannot be proved on the arm64 laptop |

### Project `immich` (4 containers)

| Container | Image (pinned = running) | RT | Caps / security | Volumes | Mem |
| --- | --- | --- | --- | --- | --- |
| immich (service `immich-server`) | `ghcr.io/immich-app/immich-server:v3.4.2@sha256:fc880c1b...` | root (0:0; tini, node) | cap_drop ALL; device `/dev/dri` | `/mnt/photos` -> `/usr/src/app/upload` rw (**Compose says `${UPLOAD_LOCATION}`; live value is `/mnt/photos`**); `/etc/localtime` ro; **anonymous volume at `/data`** (not in Compose; 4 KiB) | 766 MiB |
| immich-ml | `ghcr.io/immich-app/immich-machine-learning:v3.4.2@sha256:73940574...` | root (python) | **no cap_drop** (documented exception) | `immich-ml-cache:/cache` 1.7 GiB (model cache, re-downloadable) | 55 MiB |
| immich-redis (service `redis`) | `docker.io/valkey/valkey:9.0.1@sha256:54630441...` | 999:999 | C6 | none (no persistence volume; RDB written inside the container layer) | 14 MiB |
| immich-postgres (service `database`) | `ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf63357...` | 999:999 | C6; shm 128 MB | **bind `/var/lib/immich-postgres` -> `/var/lib/postgresql/data`** (476 MiB, 999:0 mode 700; Compose `${DB_DATA_LOCATION}`) | 198 MiB |

| Item | Detail |
| --- | --- |
| Env plain | immich `IMMICH_MACHINE_LEARNING_URL=http://immich-ml:3003`; postgres `POSTGRES_INITDB_ARGS='--data-checksums'` (quotes are literal in the list form) |
| Env secret | `DB_PASSWORD` -> `POSTGRES_PASSWORD`, `DB_USERNAME`, `DB_DATABASE_NAME` (Portainer stack env; the immich container reads `DB_*` from env too, but live env names for `immich` list no `DB_*` entries: **the server does not receive DB credentials in env. It likely uses defaults `postgres`/`postgres`**, unverified). Values never read |
| Healthchecks | immich `immich-healthcheck`; immich-ml `python3 healthcheck.py`; redis `redis-cli ping || exit 1`; postgres `/usr/local/bin/healthcheck.sh`, interval 300 s, start 300 s, start-interval 5 s. Timings for the first three: Docker defaults (30 s/30 s/3) |
| Ports | immich 2283, ml 3003, redis 6379, postgres 5432: none published. Networks: immich `proxy` + `immich-backend`; ml `immich-backend` + `immich-ml-egress` (the only network with internet, for model downloads); redis and postgres `immich-backend` only (`172.30.1.0/24`, internal) |
| Ingress | `immich.local.elmurphy.com`, `kds-media-only`, 2283. Large upload bodies and WebSocket required |
| State | **Postgres 14.19**, database `immich` (289 MB), extensions VectorChord 0.4.3 and pgvecto.rs 0.2.0, **11,398 assets, 2 users** (live `psql`). Dump: `docker exec immich-postgres pg_dumpall --clean --if-exists -U <user> | gzip` (the Immich-documented approach). Restore into an image with the same extensions, then `psql -U <user> -f dump` before Immich starts. Do not copy `/var/lib/immich-postgres` live. Photos/videos: NFS export `slow/photos` (106 GiB used, owner mapped to UID 1210 by `all_squash`). Immich also writes generated thumbnails, encoded video and `.immich` marker files under the upload root: **same dataset is shared by the original** |
| Redis | Valkey 9.0.1 (`redis_version:7.2.4` reported for compatibility). Queue/cache only, no durable data; do not migrate. Needs `vm.overcommit_memory=1` on the node (set on docker-host by Ansible) |
| Calls | immich -> `immich-redis:6379` (hostname as Compose service `redis`: **live reachable as `redis`**), `database:5432`, `immich-ml:3003`; possibly OIDC to Pocket-ID by public URL (setting is in the DB: unverified). Outbound: none required (version check, reverse geocoding is bundled; ML model download from Hugging Face via ml egress network) |
| Parallel-run hazard | **Two writers to one NFS dataset with diverging databases.** A copy that runs jobs (thumbnail, transcode, metadata extraction, storage-template migration, duplicate detection) writes to `/usr/src/app/upload` and can rename or delete files the original's DB still points to. Guards: copy gets `photos` mounted **read-only**; pause every job queue before first start (or start `immich-server` with `IMMICH_WORKERS_INCLUDE=api` only), disable the storage template, no mobile-app clients pointed at the copy, deny egress. DB copy is a dump, so the original is untouched |
| Tests | (1) `curl -fsS http://immich:2283/api/server/ping` returns `{"res":"pong"}`; `/api/server/version` equals `v3.4.2`. (2) With an API key (name only, per-user, created in the UI): `GET /api/server/statistics` `photos`, `videos`, `usage` equal the original. (3) SQL on the copy: `select count(*) from asset` = 11,398 at dump time (compare on the same day), and `select count(*) from "user"` = 2. (4) `GET /api/assets/<id>/thumbnail` returns `200` image/jpeg and `GET /api/assets/<id>/original` returns the same `sha256` as the file on the NFS path (`sha256sum`). (5) `GET /api/search/smart` returns results (ML + vector index work). (6) **Human:** log in via OIDC if configured, and view a photo in the web UI |

### Project `nextcloud` (5 containers)

| Container | Image (pinned = running) | RT | Caps | Volumes | Mem |
| --- | --- | --- | --- | --- | --- |
| nextcloud | `nextcloud:35.0.3-apache@sha256:8b59ac6b...` | apache root (0:0) master, workers 33:33 (`www-data`) | C6 | `nextcloud-html:/var/www/html` 1.2 GiB (33:33); bind `/mnt/nextcloud/nextcloud-data` -> `/var/www/html/data` rw (dir owner 1205:0 mode 770) | 113 MiB |
| nextcloud-cron | same image | root (busybox crond `/cron.sh`) | C6 | same two mounts | 41 MiB. **No healthcheck** (Compose has none; shows "Up" only) |
| nextcloud-postgres | `postgres:18.7@sha256:64c8b0d3...` | 999:999 | C6; shm 128 MB | `nextcloud-db:/var/lib/postgresql` 99 MiB (data in `18/` subdir) | 42 MiB |
| nextcloud-redis | `redis:8.12.0@sha256:56a17377...` | 999:999 | C6 + `SETPCAP` | `nextcloud-cache:/data` 40 MiB (AOF + RDB) | 5 MiB |
| nextcloud-office | `collabora/code:26.04.6.2.1@sha256:a2f5d4e8...` | 1001:1001 (`coolwsd`, `forkit`) | cap_drop ALL then 14 adds: AUDIT_WRITE, CHOWN, DAC_OVERRIDE, FOWNER, FSETID, KILL, MKNOD, NET_BIND_SERVICE, NET_RAW, SETFCAP, SETGID, SETPCAP, SETUID, SYS_CHROOT; **no `no-new-privileges`** (breaks coolforkit); `mount_jail_tree=false` | none | 25 MiB |

| Item | Detail |
| --- | --- |
| Env plain (nextcloud and cron) | `POSTGRES_DB=nextcloud`, `POSTGRES_USER=nextcloud`, `POSTGRES_HOST=nextcloud-postgres`, `REDIS_HOST=nextcloud-redis`, `NEXTCLOUD_TRUSTED_DOMAINS=nextcloud.local.elmurphy.com owncloud.local.elmurphy.com nextcloud`, `APACHE_DISABLE_REWRITE_IP=1`, `TRUSTED_PROXIES=172.20.1.0/24`, `OVERWRITEHOST=nextcloud.local.elmurphy.com`, `OVERWRITEPROTOCOL=https`, `OVERWRITECLIURL=https://nextcloud.local.elmurphy.com`, `NEXTCLOUD_INIT_HTACCESS=true`, `PHP_MEMORY_LIMIT=1G`, `PHP_OPCACHE_MEMORY_CONSUMPTION=256`, `PHP_UPLOAD_LIMIT=10G`, `APACHE_BODY_LIMIT=10737418240`. Collabora: `aliasgroup1=https://nextcloud.local.elmurphy.com:443`, `aliasgroup2=http://nextcloud:80`, `dictionaries=en_AU en_GB en_US`, `extra_params=--o:ssl.enable=false --o:ssl.termination=true --o:server_name=office.local.elmurphy.com --o:mount_jail_tree=false --o:net.frame_ancestors=https://nextcloud.local.elmurphy.com --o:num_prespawn_children=1` |
| Env secret | `NEXTCLOUD_DB_PASSWORD`, `NEXTCLOUD_REDIS_PASSWORD` (also on the redis command line `--requirepass`, so visible in `docker inspect`; in Kubernetes pass via a file or env, not args), `ADMIN_USERNAME`, `ADMIN_PASSWORD`, `COLLABORA_ADMIN_USERNAME`, `COLLABORA_ADMIN_PASSWORD`: all Portainer stack env. `config.php` in `nextcloud-html` also holds `instanceid`, `passwordsalt`, `secret`: never copy to a repo |
| Post-install hook | Compose `configs:` injects `/docker-entrypoint-hooks.d/post-installation/10-configure.sh` (mode 0555): checks `/var/www/html/data`, `occ background:cron`, `maintenance_window_start=1`, `default_phone_region=AU`, installs/enables `richdocuments` and `twofactor_totp`, then `occ richdocuments:activate-config --wopi-url=http://nextcloud-office:9980 --callback-url=http://nextcloud`. **Hook only runs on first install.** Live settings: `richdocuments wopi_url=http://nextcloud-office:9980`, `public_wopi_url=https://office.local.elmurphy.com`, `wopi_callback_url=http://nextcloud`, `trusted_proxies` = `172.20.1.0/24`, `overwrite.cli.url` = public URL. Restored `config.php` carries these, so **Service names `nextcloud`, `nextcloud-office`, `nextcloud-postgres`, `nextcloud-redis` must be kept** |
| Ports / networks | nextcloud 80, office 9980, postgres 5432, redis 6379; none published. nextcloud: `proxy` + `nextcloud-backend`; cron: `nextcloud-backend` + `nextcloud-egress`; postgres/redis: backend only; office: `proxy` + `nextcloud-backend`. Backend `172.25.0.0/16` internal |
| Ingress | `nextcloud.local.elmurphy.com` **or** `owncloud.local.elmurphy.com` -> 80. Middlewares: `kds-media-only`, `nextcloud-dav` (redirectregex `^https://([^/]+)/.well-known/(?:card|cal)dav$` -> `https://${1}/remote.php/dav`, permanent), `default-headers@file` (frameDeny, browserXssFilter, nosniff, HSTS 15552000 s incl. subdomains and preload, `X-Frame-Options: SAMEORIGIN`, request header `X-Forwarded-Proto: https`). `office.local.elmurphy.com` -> 9980, `kds-media-only`. Max upload 10 GiB so the gateway needs no body limit and long timeouts |
| Public-hostname callers | Collabora fetches per-user settings from `https://nextcloud.local.elmurphy.com` (aliasgroup1). Traefik's `proxy` alias for `nextcloud.local.elmurphy.com` keeps that call inside Docker. **In Kubernetes the office pod must resolve `nextcloud.local.elmurphy.com` to the Gateway** (CoreDNS rewrite or `hostAliases`); likewise `pocket-id.local.elmurphy.com` for server-side OIDC. Trusted proxies must become the Gateway pod CIDR, not `172.20.1.0/24` (config.php change, `occ config:system:set trusted_proxies`) |
| Healthchecks | nextcloud `curl --fail --silent http://localhost/status.php`, 30 s / 10 s / 10 retries / start 2 m. postgres `pg_isready -U nextcloud -d nextcloud`, 10 s / 5 s / 10 / 30 s. redis `redis-cli --no-auth-warning -a "$REDIS_PASSWORD" ping \| grep -q PONG`, 10 s / 5 s / 10. office `/usr/bin/coolwsd --probe --use-env-vars`, 30 s / 10 s / 10 / 2 m |
| State | **Postgres 18.7**, db `nextcloud` 43 MB (`oc_filecache` 1,764 rows, 1 user account). Dump: `docker exec nextcloud-postgres pg_dump -U nextcloud -Fc nextcloud > nc.dump`; restore: `pg_restore -U nextcloud -d nextcloud --clean --if-exists nc.dump`. Redis: cache/locks only (AOF + `dump.rdb`); safe to start empty. Data dir: NFS `slow/owncloud` export (1.6 GiB used; mapped to UID 1205 by `all_squash`; case-insensitive dataset; docs say **never run ownCloud and Nextcloud on it together**). `nextcloud-html` holds code, `config/config.php`, installed apps (`richdocuments`, `twofactor_totp`, etc.). Enabled apps (live `occ app:list`) include `richdocuments`, `twofactor_totp`, `files_lock`, `oauth2`, `photos`, `circles`. Version 35.0.3.2, no maintenance mode. 1 user. Copy `nextcloud-html` and DB with `occ maintenance:mode --on` first (consistent), then `--off` on the original; or pause cron. After any filesystem-level restore run `occ files:scan --all` |
| Calls | nextcloud -> `nextcloud-postgres:5432`, `nextcloud-redis:6379`, `nextcloud-office:9980`; office -> `https://nextcloud.local.elmurphy.com` and `http://nextcloud:80` (WOPI). cron has internet (`nextcloud-egress`) for the app store and update checks; nextcloud itself does not have it |
| Parallel-run hazard | **Two writers on the same NFS dataset with separate databases.** A copy running cron, preview generation, trashbin expiry or `files:scan` writes or deletes under `nextcloud-data`; the original's file cache goes stale. Guards: mount the data export **read-only** for the copy (Nextcloud will refuse writes and show errors, acceptable for tests), or give the copy its own `rsync`-ed dataset copy; do not start `nextcloud-cron`; deny egress; `maintenance:mode` on in the copy's `config.php` except for read tests; use a separate hostname only with an extra trusted domain |
| Tests | (1) `curl -fsS http://nextcloud/status.php` JSON has `installed:true`, `maintenance:false`, `versionstring:"35.0.3"`. (2) `occ user:list` count = 1. Do not run `files:scan` on the copy (it writes). Use SQL: `select count(*) from oc_filecache` equal (1,764 on the survey date) and `select sum(size) from oc_filecache where storage=(...)` equal. (3) WebDAV: `curl -u <app-password> -X PROPFIND -H 'Depth: 1' https://<test-host>/remote.php/dav/files/<user>/` returns `207` and the same child names as the original. (4) File checksum through the app: `curl -u ... https://<host>/remote.php/dav/files/<user>/<file> | sha256sum` equals the NFS file's `sha256sum`. (5) `GET /.well-known/caldav` returns 301 to `/remote.php/dav` (middleware replicated). (6) `curl https://office.<host>/hosting/discovery` returns XML with `wopi-discovery`; `occ richdocuments:...` config `wopi_url` as above. (7) **Human:** open a document in Collabora from the web UI and TOTP login |

### Project `wallabag` (3 containers)

| Container | Image (pinned = running) | RT | Caps | Volumes | Mem |
| --- | --- | --- | --- | --- | --- |
| wallabag | `wallabag/wallabag:2.6.15.1@sha256:2e9d9fbb...` | root (s6; nginx master) | C6 + NET_BIND_SERVICE | `wallabag-data:/var/www/wallabag/web/assets/images` 4 KiB (65534:65534) | 46 MiB |
| wallabag-mariadb | `mariadb:13.1.2@sha256:396c449c...` | 999:999 | C6 | `wallabag-db:/var/lib/mysql` 177 MiB | 96 MiB. **Restarted 11 min before the survey** (Up 11 min; Compose `MARIADB_AUTO_UPGRADE=1` is set) |
| wallabag-redis | `redis:8.12.0-alpine@sha256:5af80107...` | 999:1000 | C6 | none | 3 MiB |

| Item | Detail |
| --- | --- |
| Env plain | `SYMFONY__ENV__DATABASE_DRIVER=pdo_mysql`, `..._HOST=db`, `..._PORT=3306`, `..._NAME=wallabag`, `..._USER=wallabag`, `..._CHARSET=utf8mb4`, `..._DOMAIN_NAME=https://wallabag.local.elmurphy.com`, `..._SERVER_NAME="Wallabag"` (quotes are literal) |
| Env secret | `DATABASE_PASSWORD` (used as both the app DB password and `MYSQL_ROOT_PASSWORD`; Portainer stack env) |
| Hostnames | App uses `db` (MariaDB) and `redis` as Service names. Compose service names differ from container names (`wallabag-mariadb`, `wallabag-redis`); Kubernetes Services must be named `db` and `redis` in the wallabag namespace or the env changed |
| Ingress | `wallabag.local.elmurphy.com`, `kds-media-only`, port 80. `SYMFONY__ENV__DOMAIN_NAME` must equal the public URL (used for generated links and CSRF) |
| Healthchecks | wallabag `curl -fsS http://127.0.0.1/api/info`, default; mariadb `healthcheck.sh --connect --innodb_initialized`, interval 20 s, timeout 3 s (retries default 3); redis `redis-cli ping`, 20 s / 3 s |
| State | **MariaDB 13.1.2**, db `wallabag` (95 `wallabag_entry` rows, 1 user). Dump: `docker exec wallabag-mariadb sh -c 'exec mariadb-dump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines wallabag' > wallabag.sql`; restore with `mariadb -uroot -p... wallabag < wallabag.sql`. Never copy `/var/lib/mysql` live; note the entrypoint writes `system_mysql_backup_*.sql.zst` into the data dir on major-version upgrade. Redis is a queue, no durable data. Images volume is empty |
| Parallel-run hazard | Low. Wallabag fetches saved article URLs from the internet when content is refreshed/imported; no external identity. Guard: egress denied, no import jobs |
| Tests | (1) `curl -fsS http://wallabag/api/info` returns JSON with `appname":"wallabag"` and `version":"2.6.15"`; (2) `select count(*) from wallabag.wallabag_entry` equals the original (95 at survey time) and `wallabag_user` = 1; (3) OAuth token: `POST /oauth/v2/token` with a client (client id/secret from the DB, entered by a human) then `GET /api/entries?perPage=1` `total` = 95; (4) login page `/login` 200 with the form marker `_username`; (5) **Human:** log in with the existing account |

### Project `audiobookshelf` (1 container)

| Item | Detail |
| --- | --- |
| Image | `ghcr.io/advplyr/audiobookshelf:2.38.0@sha256:60064c23...`, pinned = running |
| Runtime | RT 0:0 (tini, node; **no user switch**), cap_drop ALL + `NET_BIND_SERVICE` (binds 80, `PORT=80` baked in env). Mem 56 MiB, no limit |
| Env | `TZ` only (image sets `CONFIG_PATH=/config`, `METADATA_PATH=/metadata`). No secrets in env; JWT secret and users in DB |
| Volumes | `audiobookshelf-data:/config` 624 MiB; `audiobookshelf-metadata:/metadata` 638 MiB (contains `absdatabase.sqlite`, 12.7 MB, plus covers and backups; both owner root); bind `/mnt/audiobooks` -> `/data/audiobooks` rw (NFS export `slow/media/audiobooks`, 30 GiB, owner mapped 1215; rw because ABS may write cover/metadata files next to books and the library config may enable "store covers with item", unverified) |
| Network | 80, not published, `proxy` (172.20.1.21). Ingress `audiobookshelf.local.elmurphy.com`, `kds-media-only`, port 80; WebSocket needed. Internet: metadata search (Audible, Google Books, iTunes), optional podcast RSS |
| Healthcheck | `wget -q --spider http://127.0.0.1/`, default timing |
| State | SQLite `absdatabase.sqlite` (+ WAL if present). ABS has built-in scheduled backups to `/metadata/backups` (zip of DB + covers); stop the app or use Settings > Backups > Create then copy the zip. Do not copy live |
| Hazard | Low-medium: a copy with the library rw could rewrite metadata sidecars (`metadata.json`, covers) on the shared audiobooks dataset. Guard: mount audiobooks read-only; disable the folder watcher |
| Tests | (1) `curl -fsS http://audiobookshelf/ping` -> `{"success":true}`; `/status` `isInit:true` and `serverVersion":"2.38.0"`. (2) `GET /api/libraries` (token) lists the same libraries; `GET /api/libraries/<id>/stats` `totalItems` equals the original. (3) `GET /api/items/<id>/file/<ino>` for one audio file returns the same `sha256` as the NFS file. (4) `GET /api/me` for the migrated user shows the same `mediaProgress` count. (5) **Human:** OIDC login if configured (unverified) and playback of a chapter |

### Project `couchdb` (1 container)

| Item | Detail |
| --- | --- |
| Image | `couchdb:3.5.3@sha256:0ba6b4b8...`, pinned = running |
| Runtime | `user: 5984:5984` (RT 5984:5984, no root phase), cap_drop ALL, no adds. Mem 47 MiB, no limit |
| Env | plain `COUCHDB_USER=admin`; secret `COUCHDB_PASSWORD` (Portainer stack env). Image sets a CouchDB cookie/secret in `local.d`? Not in volume config unless generated: **node cookie and shared secret not pinned**; unverified |
| Volume | `couchdb-data:/opt/couchdb/data` 713 MiB (5984:5984): `_users` (1 doc) and `obsidian` (**43,281 docs, 747 MB file**), live `GET /_all_dbs` and per-db info with the admin credentials from the container's own env (no value printed) |
| Network | 5984 (plus 4369, 9100 internal), not published, `proxy` (172.20.1.6). Ingress `couchdb.local.elmurphy.com`, middlewares `kds-media-only` and `obsidiancors` (CORS: allow methods `GET,PUT,POST,HEAD,DELETE`; allow headers `accept,authorization,content-type,origin,referer`; allow origins `app://obsidian.md`, `capacitor://localhost`, `http://localhost`; max-age 3600; `Vary` added; allow credentials true). Client: Obsidian LiveSync plugin on devices over the public hostname. Needs long-lived requests (`_changes` continuous) so the Gateway needs a long request timeout |
| Healthcheck | `curl -fsS http://127.0.0.1:5984/_up`, default timing |
| State | Append-only `.couch` files. Safest consistent copies: replicate (`POST /_replicate` source `obsidian` to a new instance, read-only on the source), or copy the `.couch` file; CouchDB's append-only format makes a live file copy usually consistent but this is unverified for compaction races. Do not copy during compaction |
| Hazard | Low if the copy is passive. If a LiveSync client points at the copy, edits diverge. Guard: separate hostname never given to clients; no continuous replication from the original configured on the copy |
| Tests | (1) `curl -fsS http://couchdb:5984/` JSON `version":"3.5.3"`. (2) `GET /obsidian` `doc_count` equals original (43,281 at survey, expected to differ slightly on a later day; compare `doc_count` and `update_seq` at a quiescent moment). (3) `GET /obsidian/_all_docs?limit=1` equals the same first id. (4) Fetch one document by id; body `_rev` equal. (5) CORS preflight: `curl -i -X OPTIONS -H 'Origin: app://obsidian.md' -H 'Access-Control-Request-Method: PUT' https://<host>/obsidian` returns `Access-Control-Allow-Origin: app://obsidian.md` and `Access-Control-Allow-Credentials: true`. (6) **Human:** Obsidian LiveSync "check database configuration" against the copy |

### Project `miniflux` (2 containers)

| Container | Image (pinned = running) | RT | Caps | Volumes | Mem |
| --- | --- | --- | --- | --- | --- |
| miniflux | `miniflux/miniflux:2.3.6@sha256:80e9be05...` | `user: 65534` live (image default, nobody) | cap_drop ALL | none | 21 MiB |
| miniflux-db | `postgres:19@sha256:4ea94de5...` | 999:999 | C6 | `miniflux-db-v19:/var/lib/postgresql` 114 MiB (999:999) | 57 MiB |

| Item | Detail |
| --- | --- |
| Env plain | `CREATE_ADMIN=1`, `ADMIN_USERNAME=admin`, `BASE_URL=https://miniflux.local.elmurphy.com`, `RUN_MIGRATIONS=1`; image sets `LISTEN_ADDR` |
| Env secret | `DB_PASSWORD` (inside `DATABASE_URL=postgres://miniflux:<pw>@miniflux-db/miniflux?sslmode=disable`), `ADMIN_PASSWORD` (Portainer stack env) |
| Hostname | App connects to `miniflux-db:5432`. Ingress `miniflux.local.elmurphy.com`, `kds-media-only`, 8080 |
| Healthchecks | miniflux `wget -q --spider http://127.0.0.1:8080/healthcheck`, default; db `pg_isready -U miniflux`, interval 10 s, start 30 s (timeout/retries default) |
| State | **Postgres 19.0**, db `miniflux` 42 MB: 2,219 `entries`, 33 `feeds`, 2 `users`. Dump `docker exec miniflux-db pg_dump -U miniflux -Fc miniflux > mf.dump`, restore with `pg_restore --clean --if-exists`. Note: Postgres 19 mount at `/var/lib/postgresql` (versioned subdir). The old `miniflux-db` volume (v18-era) is unused |
| Internet | Fetches the configured feeds and favicons |
| Hazard | A copy re-fetches all 33 feeds (duplicates are keyed per DB so harmless) and could trigger "mark as read" integrations (none known). Guard: egress denied, `POLLING_FREQUENCY` unaffected because disabled via no egress; start with scheduler off if desired |
| Tests | (1) `curl -fsS http://miniflux:8080/healthcheck` returns `OK`. (2) `GET /v1/version` with basic auth or API key returns `2.3.6`. (3) `GET /v1/feeds` length = 33; `GET /v1/entries?limit=1` `total` = 2,219 at survey time (equals original at dump time). (4) `GET /v1/me` username matches. (5) `GET /v1/export` OPML bodies equal (`diff`). **No human needed** |

### Project `pinchflat` (1 container)

| Item | Detail |
| --- | --- |
| Image | `ghcr.io/kieraneglin/pinchflat:v2025.6.6@sha256:4e975edf...`, pinned = running |
| Runtime | RT **0:0** (beam.smp, epmd), cap_drop ALL, no adds. Mem 98 MiB. Writes media as root onto NFS; **export squashes root to 1215 (`all_squash`)**, so files appear as 1215 |
| Env | `TZ` (plain value from Portainer env; image sets `UMASK`, `PORT=8945`). No secrets |
| Volumes | `pinchflat-data:/config` 371 MiB (root; `db/pinchflat.db` 190 MB + WAL); bind `/mnt/data/media/youtube` -> `/downloads` **rw** (same `slow/media` export, sub-path `youtube`) |
| Network | 8945, `proxy` (172.20.1.11). Ingress `pinchflat.local.elmurphy.com`, `kds-media-only`, 8945. Internet: YouTube (yt-dlp), GitHub (yt-dlp updates) |
| Healthcheck | `curl -fsS http://127.0.0.1:8945/healthcheck`, default |
| State | SQLite WAL (`pinchflat.db`), copy stopped (no app-level backup known) |
| Hazard | A copy re-downloads (or re-checks) every subscription, writes into the shared `youtube` folder, and can duplicate or overwrite files; YouTube may rate-limit the IP. Guard: egress denied, `/downloads` read-only (or emptyDir), no scheduled indexing |
| Tests | (1) `curl -fsS http://pinchflat:8945/healthcheck` 200. (2) Sources page: SQL `select count(*) from sources` and `media_items` equal (via a copied DB with `sqlite3`). (3) `GET /sources` HTML contains each channel name from the original (diff of extracted names). (4) For one downloaded item, `sha256sum` of the file under `/downloads/...` equals the original path. (5) Settings page shows the same media profile names. None need a human |

### Project `beszel` (1 container)

| Item | Detail |
| --- | --- |
| Image | `henrygd/beszel:0.21.2@sha256:b0be90bd...`, pinned = running |
| Runtime | RT 0:0, cap_drop ALL. Mem 27 MiB |
| Env | plain `DISABLE_PASSWORD_AUTH=true` (login only via Pocket-ID OIDC). No secret env; OIDC client secret and SMTP details in the DB (not Git, per docs/docker-deployment.md) |
| Volume | `beszel-data:/beszel_data` 7.2 MiB (root; PocketBase `data.db` 3.3 MB + 4 MB WAL, `auxiliary.db`) |
| Network | 8090, `proxy` with **fixed IP 172.20.1.250**. UFW rule `45876/tcp from 172.20.1.250` admits the hub to the host `beszel-agent` (listening `*:45876`). In Kubernetes this fixed-IP trust breaks. Ingress `beszel.local.elmurphy.com`, `kds-media-only`, 8090. OIDC issuer is the public Pocket-ID URL |
| Healthcheck | `/beszel health --url http://127.0.0.1:8090`, default |
| State | PocketBase SQLite WAL; copy stopped or use the PocketBase backup (Settings > Backups) |
| Hazard | A copy has the hub public key and system list: it would connect to the real agents (docker-host and Proxmox) and double-send alert emails. Guard: egress denied, SMTP unset in the copy. **Decision still open (brief): migrate vs drop** |
| Tests | (1) `curl -fsS http://beszel:8090/api/health` returns `{"message":"API is healthy."...}`. (2) PocketBase `GET /api/collections/systems/records` (admin token) count = 2 (docker-host, proxmox; confirmed in docs/docker-deployment.md) and statuses equal. (3) `/api/collections/alerts/records` count equal to the original. (4) **Human:** OIDC login through Pocket-ID |

### Project `recyclarr` (1 container)

| Item | Detail |
| --- | --- |
| Image | `ghcr.io/recyclarr/recyclarr:9.0.0@sha256:4973d11b...`, pinned = running |
| Runtime | `user` 1000:1000 baked in (RT 1000:1000 via tini). cap_drop ALL, **read-only root**, tmpfs `/tmp`. Mem 97 MiB |
| Env plain | `TZ`, `RECYCLARR_CONFIG_DIR=/portainer-stacks/recyclarr/home-infra/docker/recyclarr`, `RECYCLARR_DATA_DIR=/config`, `RECYCLARR_STATE_DIR=/config/state` (image also sets `RECYCLARR_SERVER_URL`, `ASPNETCORE_*`) |
| Env secret | `RADARR_API_KEY`, `SONARR_API_KEY`, `RECYCLARR_API_KEY` (>= 32 chars). Portainer stack env; the first two are the apps' own API keys |
| Volumes | `recyclarr-data:/config` 95 MiB (1000:1000; `state/server.db` SQLite 1.7 MB); bind `/srv/portainer/portainer-compose-unpacker/stacks` -> `/portainer-stacks` ro. **Config files come from the Git checkout that Portainer unpacks onto the host**; in Kubernetes ship `recyclarr.yml`, `settings.yml` and the four `custom-formats/*/*.json` as a ConfigMap and point `RECYCLARR_CONFIG_DIR` at it |
| Drift | Live Compose file path is `/srv/portainer/portainer-compose-unpacker/stacks/recyclarr/home-infra/docker/recyclarr/compose.yml` (different from the other stacks, which live under `/data/compose/<id>/<sha>/`). Not a behaviour difference |
| Network | 7982 (API) and 7983 (management) internal, not published, no ingress. `proxy` (172.20.1.2). Calls `radarr:7878`, `sonarr:8989` and the TRaSH Guides / GitHub raw (internet) |
| Healthcheck | `wget -q --spider http://127.0.0.1:7983/livez \|\| exit 1`, start period 300 s, other values default |
| Schedule | Syncs daily 04:00 stack TZ |
| Hazard | A copy **writes** profile/format changes to whatever Radarr/Sonarr it reaches. With `reset_unmatched_scores` it can zero scores. Guard: start with `sync --preview` only, point it only at the **copies** of Radarr/Sonarr, disable the scheduler (`settings.yml`), or scale to zero until the arrs copies are proven |
| Tests | (1) `kubectl exec ... recyclarr sync --preview` exits 0 for both instances with the same "no changes" summary as `docker exec recyclarr recyclarr sync --preview` on the original (docs/recyclarr.md). (2) `curl http://recyclarr:7983/livez` 200. (3) After the arr copies are up, compare `GET /api/v3/customformat` count and `qualityprofile` names between original and copy of Radarr and Sonarr. (4) State DB row counts equal. Automated |

### Projects with services present in Git but not in this table

None. All 14 projects in `docker/*/compose.yml` and `docker/init/compose.yml` are running.

## 2. Summary table of runtime and state

| Service | Starts as | Runs as | State type | Copy method |
| --- | --- | --- | --- | --- |
| traefik, docker-socket-proxy, portainer | root | root | acme.json, portainer.db (dropped) | not migrated |
| pocket-id | root | 1000 | SQLite WAL | stop/pause, copy DB + WAL, same key |
| radarr, sonarr, lidarr, prowlarr | root (s6) | 1215 | SQLite WAL | app backup zip |
| qbittorrent, sabnzbd | root (s6) | 1215 | files + SQLite | config only; stop |
| qbitwebui | root | root | SQLite WAL | stop |
| plex | root (s6) | 1000 | SQLite + Preferences | stop or Plex DB backup |
| tautulli, seerr | root / 1000 | 1000 | SQLite | app backup / stop |
| jellyfin | 1000 | 1000 | SQLite WAL x6 | SQLiteBackups / stop |
| immich + postgres 14.19 | root / 999 | root / 999 | Postgres, NFS | `pg_dumpall` |
| nextcloud + postgres 18.7 + redis 8.12 | root | www-data / 999 | Postgres, NFS, files | `pg_dump -Fc`, maintenance mode |
| wallabag + MariaDB 13.1.2 + redis | root | root / 999 | MariaDB | `mariadb-dump` |
| audiobookshelf | root | root | SQLite | ABS backup |
| couchdb 3.5.3 | 5984 | 5984 | append-only files | replicate |
| miniflux + postgres 19.0 | 65534 / 999 | 65534 / 999 | Postgres | `pg_dump -Fc` |
| pinchflat | root | root | SQLite WAL | stop |
| beszel | root | root | PocketBase SQLite | stop / PocketBase backup |
| recyclarr | 1000 | 1000 | SQLite + Git files | ConfigMap |

Images that start as root and drop privileges: all LinuxServer images (radarr, sonarr, lidarr, prowlarr, qbittorrent, sabnzbd, tautulli), plex (s6, `PUID/PGID`), pocket-id (`PUID/PGID`), nextcloud (Apache master root, workers `www-data`), wallabag (s6), Postgres/MariaDB/Redis/Valkey (entrypoint root then gosu). Images that never use root at runtime in Compose: jellyfin (1000), couchdb (5984), recyclarr (1000), seerr (node), miniflux (65534 per live inspect), collabora (1001).

## 3. Dependency graph and migration order

```text
pocket-id <- beszel, (immich, nextcloud, others if OIDC; unverified)
prowlarr -> radarr, sonarr, lidarr -> qbittorrent, sabnzbd -> /mnt/data (NFS media)
radarr, sonarr -> plex, jellyfin (notify) ; recyclarr -> radarr, sonarr
plex -> tautulli, seerr ; seerr -> radarr, sonarr, plex
qbittorrent -> qbitwebui
immich -> immich-postgres, immich-redis, immich-ml ; NFS photos
nextcloud -> nextcloud-postgres, nextcloud-redis, nextcloud-office (WOPI via public name) ; NFS owncloud
wallabag -> db, redis ; miniflux -> miniflux-db ; couchdb, audiobookshelf, pinchflat standalone
```

Recommended order, lowest risk first. Each step is also the proof for the platform feature it uses.

| # | Step | Reason |
| --- | --- | --- |
| 1 | miniflux + postgres 19 | Smallest, one dependency, plain dump/restore, no NFS, no external identity. Proves Postgres StatefulSet, Secret, Gateway route |
| 2 | wallabag + MariaDB + redis | Same pattern with MariaDB and a hostname baked into env; proves non-Postgres restore |
| 3 | couchdb | Single container, PVC only, CORS middleware equivalent and long-lived connections |
| 4 | audiobookshelf | First NFS volume (rw, own export), WebSocket route |
| 5 | pocket-id | Needed before any OIDC-dependent app is tested end to end; proves issuer-URL and CoreDNS rewrite approach |
| 6 | beszel | Depends on Pocket-ID; decide drop vs migrate first |
| 7 | seerr, tautulli | Low risk with egress denied; need a Plex/Arr copy only for functional checks |
| 8 | jellyfin | Read-only media NFS; no external identity; iGPU test is deferred to cutover |
| 9 | nextcloud (+ postgres, redis, collabora) | Needs the public-hostname resolution from step 5 and read-only data mount |
| 10 | immich (+ postgres 14, valkey, ml) | Highest data volume, shared photos dataset, extension-bearing Postgres image |
| 11 | recyclarr, prowlarr, radarr, sonarr, lidarr | All write to the library or indexers; only with imports/search disabled and egress denied |
| 12 | plex | Server identity shared with plex.tv; last of the media front ends |
| 13 | qbittorrent, qbitwebui, sabnzbd | Tracker/Usenet identity risk; never run unpaused in parallel; migrate only at cutover |

## 4. Secrets (names only)

"Today" is where the value lives now. Proposed item path is `kubernetes/<item>` with the field name shown. 1Password item names are proposals.

| Service | Variable / secret | Today | Proposed `kubernetes` vault item : field |
| --- | --- | --- | --- |
| pocket-id | `ENCRYPTION_KEY` | host file `/etc/pocket-id/encryption-key`, copied to `/srv/init/.env` | `pocket-id` : `encryption-key` |
| pocket-id | `MAXMIND_LICENSE_KEY` | Ansible secret, `/srv/init/.env` | `pocket-id` : `maxmind-license-key` |
| traefik (dropped) | `CF_DNS_API_TOKEN`, `CF_API_EMAIL` | `/srv/init/.env` | existing Cloudflare item (cert-manager) : `api-token` |
| radarr, sonarr, lidarr, prowlarr | app API key | generated by app in `config.xml` | `<app>` : `api-key` |
| radarr | `RADARR_API_KEY` (to recyclarr) | Portainer stack env | `radarr` : `api-key` |
| sonarr | `SONARR_API_KEY` (to recyclarr) | Portainer stack env | `sonarr` : `api-key` |
| recyclarr | `RECYCLARR_API_KEY` | Portainer stack env | `recyclarr` : `api-key` |
| qbitwebui | `ENCRYPTION_KEY` | Portainer stack env | `qbitwebui` : `encryption-key` |
| qbittorrent | WebUI user/password; tracker passkeys | in `qBittorrent.conf` / torrent files | `qbittorrent` : `webui-password` |
| sabnzbd | API key, NZB key, Usenet credentials | in `sabnzbd.ini` | `sabnzbd` : `api-key`, `usenet-password` |
| plex | `PLEX_CLAIM` | Portainer stack env (one-shot token) | `plex` : `claim-token` (only for a new server) |
| plex, tautulli, seerr | Plex token, API keys | app config | `plex` : `token`; `tautulli` : `api-key`; `seerr` : `api-key` |
| jellyfin | API keys, user passwords | app DB | `jellyfin` : `api-key` |
| immich | `DB_PASSWORD`, `DB_USERNAME`, `DB_DATABASE_NAME` | Portainer stack env | `immich` : `db-password`, `db-username`, `db-name` |
| nextcloud | `NEXTCLOUD_DB_PASSWORD` | Portainer stack env | `nextcloud` : `db-password` |
| nextcloud | `NEXTCLOUD_REDIS_PASSWORD` | Portainer stack env | `nextcloud` : `redis-password` |
| nextcloud | `ADMIN_USERNAME`, `ADMIN_PASSWORD` | Portainer stack env | `nextcloud` : `admin-user`, `admin-password` |
| nextcloud (config.php) | `instanceid`, `passwordsalt`, `secret` | `nextcloud-html/config/config.php` | `nextcloud` : `config-secret` (restored with the volume, not injected) |
| nextcloud-office | `COLLABORA_ADMIN_USERNAME`, `COLLABORA_ADMIN_PASSWORD` | Portainer stack env | `collabora` : `admin-user`, `admin-password` |
| wallabag | `DATABASE_PASSWORD` (app and MariaDB root) | Portainer stack env | `wallabag` : `db-password` |
| couchdb | `COUCHDB_PASSWORD` | Portainer stack env | `couchdb` : `admin-password` |
| miniflux | `DB_PASSWORD`, `ADMIN_PASSWORD` | Portainer stack env | `miniflux` : `db-password`, `admin-password` |
| beszel | OIDC client secret, SMTP credentials | PocketBase DB (volume) | `beszel` : `oidc-secret`, `smtp-password` |
| portainer (dropped) | Git credential, stack env store | `portainer-data` | not migrated |
| Git/Renovate etc. | none | n/a | n/a |

Note: Portainer's stack-environment store is the source for ~17 values. Extracting them needs the Portainer UI or API (not done: read-only brief and it would expose values). Alternatively, the live container env holds them but must not be printed; a worker with approval can pipe them straight into `op item create` without display.

## 5. Hostnames served today

All names resolve to the docker-host (10.77.20.246) and are served by Traefik on 443 with a `*.local.elmurphy.com` wildcard certificate (Let's Encrypt DNS-01 via Cloudflare). Port 80 redirects to 443.

| Hostname | Routes to | Middlewares | Port |
| --- | --- | --- | --- |
| `traefik.local.elmurphy.com` | Traefik dashboard (`api@internal`) | `kds-media-only` | 443 |
| `portainer.local.elmurphy.com` | portainer | `kds-media-only` | 9000 |
| `pocket-id.local.elmurphy.com` | pocket-id | `kds-media-only` | 1411 |
| `truenas.local.elmurphy.com` | **`https://10.77.20.101` (TrueNAS VM, outside Docker, self-signed cert, `insecureSkipVerify` via `insecure-internal` transport, `passHostHeader`)** | `kds-media-only`, `default-headers`, `https-redirectscheme` | 443 |
| `radarr` / `sonarr` / `lidarr` / `prowlarr.local.elmurphy.com` | same-named container | `kds-media-only` | 7878 / 8989 / 8686 / 9696 |
| `qbittorrent` / `qbitwebui` / `sabnzbd.local.elmurphy.com` | same-named container | `kds-media-only` | 8080 / 3000 / 8080 |
| `plex.local.elmurphy.com` | plex | **none (open to KDS)** | 32400 |
| `jellyfin.local.elmurphy.com` | jellyfin | **none (open to KDS)** | 8096 |
| `tautulli` / `seerr.local.elmurphy.com` | same-named container | `kds-media-only` | 8181 / 5055 |
| `immich.local.elmurphy.com` | immich | `kds-media-only` | 2283 |
| `nextcloud.local.elmurphy.com`, `owncloud.local.elmurphy.com` | nextcloud | `kds-media-only`, `nextcloud-dav`, `default-headers` | 80 |
| `office.local.elmurphy.com` | nextcloud-office | `kds-media-only` | 9980 |
| `wallabag`, `miniflux`, `couchdb` (+`obsidiancors`), `pinchflat`, `beszel`, `audiobookshelf` `.local.elmurphy.com` | same-named container | `kds-media-only` | 80, 8080, 5984, 8945, 8090, 80 |

TLS policy (`traefik-dynamic.yml`): default options TLS 1.2 minimum, six ECDHE cipher suites (AES-GCM and ChaCha20), `sniStrict`, curves X25519/P-256/P-384; `modern` option (TLS 1.3 only) exists but no router uses it (none sets `tls.options`). Direct (non-Traefik) listeners: `jellyfin` 8096 (tailnet only), `portainer` 9443 (allowlisted for the external interface), `qbittorrent` 25565 tcp/udp.

Internal-only aliases on the `proxy` network: Traefik answers for `pocket-id.local.elmurphy.com` and `nextcloud.local.elmurphy.com`.

## 6. Host-level dependencies not in Compose

| Item | Detail | Evidence |
| --- | --- | --- |
| NFS mounts | Five in Ansible (`nfs_mounts`), all NFSv4.2, `rw,hard,_netdev,retry=3,x-systemd.mount-timeout=240s,x-systemd.automount,x-systemd.idle-timeout=600,nofail`, server 10.77.20.101. `/mnt/data` <- `slow/media` (7 TiB quota, 4.3 TiB used); `/mnt/photos` <- `slow/photos` (106 GiB); `/mnt/nextcloud` <- `slow/owncloud` (1.6 GiB); `/mnt/music` <- `slow/media/music` (291 GiB, child dataset); `/mnt/audiobooks` <- `slow/media/audiobooks` (30 GiB, child dataset). Live `rsize/wsize=1048576`, `timeo=600`, `sec=sys`. Exports are `root_squash,all_squash`, mapped to 1215 (media), 1210 (photos), 1205 (owncloud), 1225 (backups); restricted to host 10.77.20.246 only. **A new cluster node address must be added to the allowed hosts of media, photos, music, audiobooks and owncloud exports** (brief: additive TrueNAS change) | `findmnt -t nfs,nfs4`, `/etc/fstab`, docs/truenas-storage.md |
| Child datasets | `/mnt/data/music` and `/mnt/data/audiobooks` exist under `/mnt/data` (parent export). The parent export shows these as directories (ownership 1215), **but a separate child dataset is exported at `/mnt/music` and `/mnt/audiobooks`**. Which path holds the data when reached through the parent mount (NFSv4 crossmnt) is unverified | `stat` of `/mnt/data/music` |
| Drift: stale fstab | `/etc/fstab` also has `/mnt/owncloud` -> `slow/owncloud` (automount) not in Ansible and not used by any container | `grep nfs /etc/fstab` |
| Mount ownership | `/mnt/data/*` 1215:1215 mode 775 (`torrents`, `usenet` 755); `/mnt/photos`, `/mnt/music`, `/mnt/audiobooks` top dir root 755 (idle automount shows the mountpoint, not the share); `/mnt/nextcloud` root 770; `nextcloud-data` 1205:0 770 | `stat` |
| Host users | `photos` UID/GID 1210 and `media` UID/GID 1215 created by Ansible | `storage.yaml` |
| Docker daemon | json-file logs 20m x 3, `live-restore: true`; image prune timer weekly (`docker-image-prune.timer`) | `daemon.yaml`, `systemctl list-timers` |
| Kernel | `vm.overcommit_memory=1` (`/etc/sysctl.d/90-docker-redis.conf`), `vm.swappiness=10`; 8 GB swap file with zswap (group_vars). Needed for Redis/Valkey background saves on the Kubernetes node as well | `sysctl` |
| Firewall | UFW active: allow all on `tailscale0`; `45876/tcp` from 172.20.1.250 (Beszel hub -> agent). `DOCKER-USER` chain: established/related return, invalid drop, allow new TCP 80, 443, 9443, 25565 and UDP 25565 on `eth0`, TCP 8096 only from `tailscale0` 100.64.0.0/10, drop all other new inbound on `eth0` | `ufw status`, `iptables -S DOCKER-USER` |
| Router | Per docs: DFLT and KDS reach docker-host on 443 only; MGMT 443 only (brief) | docs/docker-deployment.md |
| Beszel agent | `beszel-agent.service` (binary, outside Ansible) listens `*:45876`; `beszel-agent-update.timer` runs daily ~02:00 UTC | `systemctl`, `ss -tlnp` |
| Tailscale | `tailscaled` on the host; direct fallback for Jellyfin and SSH use the tailnet | `systemctl` |
| Cron / timers touching containers | Only `docker-image-prune.timer` (touches images). No crontabs for root or `mm`; `/etc/cron.d` has only e2scrub and sysstat. Nextcloud cron and Recyclarr schedules are inside containers | `systemctl list-timers`, `ls /etc/cron.d` |
| DRI | `/dev/dri/renderD128` group 992 (`render`, member `mm`), `card0`/`card1` group 44 (`video`). Containers using it: plex (no `group_add`), jellyfin (`group_add 992`), immich (no `group_add`; runs as root) | `ls -ln /dev/dri` |
| Host files read by containers | `/srv/init/traefik.yml`, `/srv/init/traefik-dynamic.yml`, `/srv/init/.env` (names: `CF_DNS_API_TOKEN`, `CF_API_EMAIL`, `ENCRYPTION_KEY`, `MAXMIND_LICENSE_KEY`), `/etc/pocket-id/encryption-key`, `/srv/portainer/portainer-compose-unpacker/stacks` (recyclarr config), `/etc/localtime` (immich), `/var/lib/immich-postgres` (Postgres data), `/run` (Portainer, socket proxy) | `docker inspect`, `ls /srv` |
| Backups | `/srv/migration-backups/` (ownCloud migration backup, Sep 2026) exists on the host | `ls /srv` |

## 7. Git vs live

| Item | In Git | Live | Note |
| --- | --- | --- | --- |
| 34 containers in 14 projects | yes | yes | no container missing or extra |
| Running images | pinned digests | identical | none drifted |
| `immich` upload mount | `${UPLOAD_LOCATION}` | `/mnt/photos` | value from Portainer env |
| `immich` `/data` anonymous volume | not declared | present (4 KiB) | image `VOLUME` |
| Jellyfin `/transcode` | removed | absent | consistent with Compose (docs text is stale) |
| Immich-ml `cap_drop` | none (documented exception) | none | consistent |
| Pocket-ID, Portainer, Traefik `cap_drop` | none | none | documented exceptions |
| `/etc/fstab` `/mnt/owncloud` | not in Ansible | present | stale entry |
| Unused volumes | none | `miniflux-db` (99 MiB), four anonymous volumes | leftovers |
| Beszel agent | not in Ansible | systemd unit + update timer | docs say outside Ansible |
| UFW rule for Beszel hub | `firewall_allow_ports` | present, matches 172.20.1.250 | docs mention an older runtime rule on 172.20.1.8; live shows .250 |
| Multiple Compose config paths | n/a | `docker compose ls` shows several Portainer commit directories per project | Portainer leftovers, harmless |
| `docker/portainer-stacks.yaml` | 13 stacks | 13 Portainer-style projects + `init` | consistent; **Portainer-side stack state not read** |
| In Git, not running | none | | |
| Running, not in Git | beszel-agent (host binary), Tailscale, stale fstab entry, `/srv/migration-backups` | | |
| Plex, prowlarr, wallabag-mariadb | | restarted within 11 minutes before the survey | recent Portainer redeploys, so live values were read from fresh containers |

## 8. Open questions (not answerable read-only)

1. Portainer stack environment values: which variables each stack has and whether any extra ones exist (names would need Portainer's API/UI).
2. Which apps use Pocket-ID OIDC (Immich, Nextcloud, Audiobookshelf, Seerr, Jellyfin): the client list is inside `pocket-id.db` and each app's DB.
3. Download-client and indexer hostnames stored inside the Radarr/Sonarr/Lidarr/Prowlarr databases and whether they use Docker service names or IPs.
4. How Immich server authenticates to Postgres (no `DB_*` names on the live server env).
5. Whether Plex's DRM access works through its group membership (no `group_add`) and which supplementary groups apply under Kubernetes.
6. The exact files each Plex and Pocket-ID image provides for safe consistent backup (no `sqlite3` binary verified in the images).
7. Whether `/mnt/data/music` and `/mnt/data/audiobooks` are empty directories or crossmount child datasets, and whether any container reads them via `/mnt/data`.
8. Jellyfin config ownership: files owned by user `ansible` while the process runs as 1000 (does 1000 own anything).
9. Beszel: drop or migrate, and how the agent connects (hub currently pinned to 172.20.1.250).
10. CouchDB node name, cookie and secret persistence (not visible in env).
11. Whether the cluster node needs `vm.overcommit_memory=1` set via Talos machine config (Redis/Valkey warn otherwise).
12. Qbittorrent `BT_backup` handling: a verified "start paused" mechanism for a restored profile.
13. Plex's actual `PlexOnlineToken` state and whether `ADVERTISE_IP` is the only custom connection setting (Preferences.xml not read, holds a token).
