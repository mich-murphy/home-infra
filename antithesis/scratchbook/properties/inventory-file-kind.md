# inventory-file-kind

`scripts/check-portainer-drift.sh:58-76` — Discovery uses find by name. Use regular files as controls and check the direction of drift.

**Observation:** A directory at a declared compose.yml path counts as a missing file, never as a successful match. Replace a regular file with a same-name directory during a checkout change.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
