# release-floor-selection

`ansible/group_vars/routeros.yaml:52-65` — The examples in ansible/tests/routeros-version.yaml distinguish 7.24.8 from 7.25.0 and 7.25.3. Model the checked numeric prefix, not an upstream prerelease policy.

**Observation:** Compare the actual flag with a numeric tuple oracle for the long-term minor and the stable floor. Generate exact boundaries, neighbouring patches, later minors and channel labels.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
