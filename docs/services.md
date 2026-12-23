# Services in each stack

Each stack is a Compose file in `docker/`. Ansible deploys the `init` stack to
`/srv/init`. Portainer deploys the stacks in `docker/portainer-stacks.yaml`.
For details, see [Docker deployment](docker-deployment.md).

Traefik serves most apps on the shared `proxy` network. It gets its certificates
from Let's Encrypt by using a Cloudflare DNS challenge.

The following table lists the services in each stack:

| Stack | Services |
| --- | --- |
| `init` | Traefik, socket proxy, Portainer, and Pocket ID |
| `arrs` | Radarr, Sonarr, Lidarr, and Prowlarr |
| `recyclarr` | Recyclarr |
| `downloads` | qBittorrent, qbitwebui, and SABnzbd |
| `plex` | Plex, Tautulli, and Seerr |
| `jellyfin` | Jellyfin |
| `immich` | Immich server, Immich machine learning, PostgreSQL, and Valkey |
| `nextcloud` | Nextcloud, cron, PostgreSQL, Redis, and Collabora |
| `miniflux` | Miniflux and PostgreSQL |
| `couchdb` | CouchDB for Obsidian sync |
| `audiobookshelf` | Audiobookshelf |
| `pinchflat` | Pinchflat |
| `beszel` | Beszel monitoring hub |

Before you change a stack, read the
[Docker hardening policy](docker-hardening.md).

## Service guides

- [Media metadata](media-metadata.md)
- [Nextcloud](../docker/nextcloud/README.md)
- [Recyclarr](recyclarr.md)
