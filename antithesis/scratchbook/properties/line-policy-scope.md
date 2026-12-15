# line-policy-scope

`scripts/check-comments.py:281-313,378-418` — The all-files mode adds policy checks that explicit filenames do not. Check the policy function separately and avoid interpreting scanner output as a link verdict.

**Observation:** Compare diagnostic kind and line with generated linked and unlinked markers and exempt paths. Move a link to the next line or move a directive across fixture boundaries.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
