# mount-scan-completeness

`tests/docker-mounts.sh:39-85,87-104` — The filesystem walk and YAML queries are process substitutions. Observe producer diagnostics separately from the parent exit status.

**Observation:** On unreadable input to the YAML parser or a missing Docker root require failure and no success banner. Truncate a file mid-update or remove the scanned root.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
