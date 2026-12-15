# nextcloud-storage-join

`docker/nextcloud/README.md:3-6` and `ansible/roles/docker-host/defaults/main.yaml:38-53` and `docker/nextcloud/compose.yml:44-50,91-97` — Render the actual role variables with a synthetic address. Resolve by deepest path-component prefix, not string prefix; verify both data targets independently. This checks declarations, not mounted bytes.

**Observation:** For each synthetic NAS address and relative data path, compare both resolved destinations with that NAS plus /mnt/slow/owncloud/nextcloud-data and the suffix. Vary the NAS endpoint and path components without touching the real inventory.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
