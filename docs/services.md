# Kubernetes services

Flux deploys the apps listed in [the home cluster configuration](../kubernetes/clusters/home/apps/apps.yaml). Each app's release or workload, storage, and network policy live under [`kubernetes/apps/`](../kubernetes/apps/). Cilium routes app traffic through the `home`, `media`, and `admin` gateways. See [Gateways and network policy](runbooks/gateways.md) for who can reach each one.

## Service guides

- [Media metadata](media-metadata.md)
- [Recyclarr](recyclarr.md)
- [Restore app data, including Nextcloud](runbooks/restore-apps.md)

## Update qBittorrent

Before approving a qBittorrent image update in Renovate's Dependency Dashboard,
check the allowed-client list of every private tracker. This applies to digest
updates too. If any tracker doesn't allow the new version, keep the current pin.
