# shared-export-recovery

`docker/nextcloud/compose.yml:44-50,91-97` — Run two long-lived synthetic consumers sharing the declared mount. Confirm interruption, unchanged container IDs, a healthy control and fresh opens after recovery.

**Observation:** After healing, a new writer marker is read byte-for-byte through a second container and the export, with no local copy. Interrupt one of two exports; keep the other available as a control.

**Instrumentation:** Sometimes is missing (see [scan](../existing-assertions.md)).
Capture events at the operation boundary described above; sample-only health checks are insufficient.

**Open Questions:** Can the runtime provide independently faultable endpoints and verify the untouched control throughout the outage? A shared outage would not isolate single-export recovery.
