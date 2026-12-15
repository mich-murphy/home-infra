# boot-unit-dependencies

`ansible/roles/docker-host/tasks/startup.yaml:10-43` — Render the copy content and its mount_units variable from registered stdout values, not the fixture's simplified path substitution. Check for empty resets as well as extra units. Does not test systemd-escape itself. Check that a handler flush separates copy from engine start.

**Observation:** Compare both mount dependency lists with generated escaped unit outputs and reject Requires, RequiresMountsFor, BindsTo and PartOf. Vary empty, reordered and expanded lists before a reload.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
