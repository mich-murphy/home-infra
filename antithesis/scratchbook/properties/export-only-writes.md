# export-only-writes

`docker/nextcloud/compose.yml:44-50,91-97` — Both consumers bind the same data subtree with rslave. Hold a view of the underlying directory before mounting and a separate export reader; check both even for failed operations. This is an inferred placement requirement, not an assertion of fsync durability. Validate the local view with a control marker. Log pending writes outside the partition; missing recovery evidence is inconclusive.

**Observation:** No attempted operation leaves a marker in the pinned local view; every successful close yields exact bytes on the intended export after recovery. Partition NFS before bind creation and during idle expiry.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Capture events at the operation boundary described above; sample-only health checks are insufficient.

**Open Questions:** None within this scope.
