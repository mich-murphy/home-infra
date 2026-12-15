---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Antithesis Fit

## Prioritized findings

1. **Catalog-wide — separate local checks from search budget.** All 12 Hegel entries have input/output oracles: `mount-source-identity`, `idle-backing-identity`, `boot-unit-dependencies`; `inventory-path-difference`, `inventory-row-integrity`, `nfs-bind-propagation`, `checkout-bind-ownership`; `condition-diagnostics`, `release-floor-selection`, `service-field-selection`, `literal-comment-boundaries`, `line-policy-scope`. Fake `findmnt` and rendered-unit fixtures test predicates, not changing mount namespaces or boot. Keep these in local CI, not as SDK `Always` properties; in particular, `rslave` syntax acceptance is not live propagation.
2. **P0 — deliberately reach the two storage windows.** `export-only-writes` crosses bind creation/idle expiry and export loss; `guard-through-mutation` uses saved `findmnt` results before a later action (`storage.yaml:47–95`). Keep `Always`, but drive each named window explicitly before varying overlap; record that each window was hit. Check the hidden local view even on failed writes and recovered bytes for successful closes; trace mount identities at the mutation boundary, not just task status.
3. **P1 — put `mount-replay-converges` first after P0.** `storage.yaml:50–95` gates remount on changes in the current play, so clean replay can report success with stale live flags. Prove an uninterrupted control changes the live option, then interrupt after persistence and before remount; vary cut points and export recovery. `Sometimes` shows one recovery only; after a qualifying successful replay, also check desired fstab and live flags with `Always` so mixed outcomes cannot pass unnoticed.
4. **P1 — baseline systemd behavior before searching.** `idle-expiry-continuity` and `failed-job-progress` each have a direct VM regression: confirm expiry and compare invocation ID/stop history; boot with one export unavailable and observe the settled failed job plus Docker activation. Add search only for ordering variation (reader release/reaccess or other mount jobs settling around the failure). Keep expiry `Always` tied to confirmed expiry; use a quiet terminal check for boot progress once the failed job is known, not a `Sometimes` hit as proof of reliable progress.
5. **P1 — `checkout-refresh` is integration-first.** Its evidence specifies a fresh open after redeploy in the same container, not a held descriptor. Two revisions on the stable-parent bind suffice for the baseline. Use `Always` for fresh opens after a qualifying completed redeploy; reserve search for overlapping redeploys or interruption/retry with a known final revision. `Sometimes` can miss stale reads even when it witnesses a good one.

## Passes

- The catalog already distinguishes local policy from runtime behavior. Placement and stale authorization are strong search candidates: single schedules can reproduce each edge, but not cover the combinations of namespace change, controller timing and storage loss.
- The topology preserves the distinct host/export boundary and calls for independent observations. The tracked-source scan found no SDK assertions, so all proposed events are new, not replacements for existing hooks.

## Assumptions

- This is a static fit assessment from local artifacts, not a runtime result. Scope response is pending. Use synthetic exports, payloads and Git revisions only; a plain-directory stand-in cannot establish kernel mount behavior.

## Open Questions

- Can hosted timelines exercise real systemd, Docker, NFSv4.2 and the deliberate interruption windows? If unverified, start on isolated VMs; do not infer hosted feasibility from a VM result.
- Can the harness reliably witness each targeted boundary and distinguish missing observation from success? Validate with directed controls before spending search budget.
