# Services in each stack

Each stack is a Compose file in `docker/`. Ansible deploys the `init` stack to
`/srv/init`. Portainer deploys the stacks in `docker/portainer-stacks.yaml`.
For details, see [Docker deployment](docker-deployment.md).

Traefik serves most apps on the shared `proxy` network. It gets its certificates
from Let's Encrypt by using a Cloudflare DNS challenge.

The following table lists the services in each stack:

| Stack | Services |
| --- | --- |
| `init` | Traefik and socket proxy. Portainer and Pocket ID are stopped. |
| `beszel` | Beszel monitoring hub, stopped |

Before you change a stack, read the
[Docker hardening policy](docker-hardening.md).

## Service guides

- [Media metadata](media-metadata.md)
- [Nextcloud](nextcloud-cutover.md)
- [Recyclarr](recyclarr.md)
