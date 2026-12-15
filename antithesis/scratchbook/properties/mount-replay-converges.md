# mount-replay-converges

`ansible/roles/docker-host/tasks/storage.yaml:50-95` — The remount condition uses aggregate change in the current play. First prove the selected option is effective on an uninterrupted control; use a disposable read-only/read-write transition and verify the live flags, not just fstab. Confirm the live option is still old before replay. Prevent unrelated fstab edits from triggering a remount.

**Observation:** After interrupting between persistence and remount, observe a completed replay with desired fstab and effective live option on the same target. Terminate the play explicitly, restore the export, then rerun in a quiet period.

**Instrumentation:** Sometimes is missing (see [scan](../existing-assertions.md)).
Capture events at the operation boundary described above; sample-only health checks are insufficient.

**Open Questions:** None within this scope.
