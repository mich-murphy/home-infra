# comment-cli-agreement

`scripts/check-comments.py:307-313,378-418` — Limit comparison to eligible paths: --all adds issue and suppression rules and uses git ls-files. The scratch Git directory must not inherit the caller’s index.

**Observation:** Compare both CLI statuses and ordered diagnostics against the generated comment lines in a disposable Git index. Change extension, comment positions and URL-only exemptions.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
