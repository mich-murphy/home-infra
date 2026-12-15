---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Interactions and non-implications

- **Recovery:** `reconciliation-windows` records which transition was reached.
  `boot-job-order` checks all jobs, not just the failed one.
  `replay-effective-state` checks every successful result, whereas a recovery
  witness alone does not. `shared-export-recovery` requires a second reader.
- **Storage:** `mount-source-identity` and `idle-backing-identity` cover disjoint
  live states. Neither implies `guard-through-mutation`: observations go stale.
  `mount-replay-converges` adds interruption; correct source alone does not
  prove correct options. `mount-probe-status` is a prerequisite for both
  identity decisions. `nextcloud-storage-join` connects role and Compose
  declarations; `export-only-writes` checks placement end to end.
- **Boot:** `boot-unit-dependencies` is structural evidence for
  `idle-expiry-continuity` and `failed-job-progress`, not a proof of either.
  `nfs-bind-propagation` concerns another mount namespace. An available
  daemon and a correct bind declaration still do not imply export availability.
- **Redeployment:** `inventory-row-integrity` precedes
  `inventory-path-difference`; duplicate rows can collapse under set comparison.
  `checkout-bind-ownership` reduces one stale-bind risk; `checkout-refresh`
  additionally observes the bytes after replacement.
  `inventory-file-kind` checks what counts as a file. `running-project-difference`
  compares names, not revisions. `mount-scan-completeness` must hold before
  a clean mount scan is meaningful.
- **Configuration:** `condition-diagnostics` concerns YAML types, not expression
  truth. `release-floor-selection` and `service-field-selection` share a
  numeric prefix but have different cutoffs. `literal-comment-boundaries` and
  `line-policy-scope` can flag the same line independently. `comment-cli-agreement`
  isolates the shared part of both CLI modes.

## Assumptions

Edges describe possible shared failures, not proven logical dominance.

## Open Questions

None about the grouping.
