---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Research and test brief

Base: main at the revision above; branch `test/property-catalog`. Preserve the
pre-existing untracked `docs/simplification-plan.md`. No external scope reply
yet; null in provenance means unanswered, not an explicit opt-out.

## Scope and decision rule

“generate a property catalog” before “create property based tests”; “Do not
fix problems”. Compare the unchanged implementation with contract-derived
outcomes on generated inputs. A discrepancy must survive an isolated standalone
reproduction before it gets one report per cause in `faults/`. Keep failures
active. Test harness mistakes go in the run ledger, not production reports.

## Ownership

GPT-6.2-Sol discovery covered storage, deployment and validation. The Compose
worker owned the shell properties and six reports. Four catalog evaluators,
an independent contract reviewer and a fresh research reviewer examined the
boundaries. Parent owns the remaining tests, synthesis and final acceptance.
All assignments are closed.

## Assumptions

No infrastructure access. Hold source, runner and tools fixed; vary only disposable
inputs. Hegel for callable and command surfaces, not a UI campaign. Target thousands
of examples for in-process decisions; shell cases use a smaller exploratory budget
because each starts several programs. Counts are budgets, not statistical thresholds.
Require exact outcomes on every case; report partial coverage separately.

## Run ledger

- At the recorded base, the existing comment self-test, Ansible condition
  checker, source-only drift and mount fixtures passed. They do not exercise
  all generated cases. The first Nix dependency fetch timed out; completing
  the build supplied Ansible Core 2.21.1 and yq-go 4.53.2.
- The first generated condition run passed a raw control character to PyYAML,
  terminating the adapter and the next test. The adapter now serializes the
  full value with escapes. A second run exposed an oracle error: an empty
  list used as the whole field has zero members, not one list member. Derive
  indices from the serialized shape, retaining nested lists as invalid entries.
  Both condition tests passed on targeted and full reruns.
- The Compose worker initially expected invented wording for a malformed
  non-bind. The revised contract requires rejection identifying the exact
  service and source; missing and wrong types both still fail. Independent
  review added incomplete scans, project labels and directory inputs.
  The worker's six reproductions were rerun independently. The final suite
  generates both bad type variants separately.
- A scale check on 200,000 repeated lines followed by prose produced one
  diagnostic at 200001 for each of HCL, JSONC, TOML, YAML, cloud template,
  INI, CFG and gitignore. A long condition list reported the invalid final
  member at index 200000. These are scanner probes, not grammar validation
  or benchmarks.
- Parent acceptance on unchanged source: [full command and issue map](../../tests/properties/README.md).
  Node 24.22.3: 35 tests, 25 pass, 10 fail, 0 skipped, exit 1. All ten
  standalone reproductions confirmed. No production changes or suppressed
  failures. The local scope is covered; VM behaviour remains unverified.

## Follow-up: approved remediation and runtime checks

The follow-up “do it” on the four-stage plan supersedes the initial no-fixes
constraint for the ten reported validators. Preserve all 35 checks, make them
a merge gate, and test storage hypotheses in a disposable Ubuntu guest only.
Do not change deployed mounts, run against live infrastructure, or silently
repair new lifecycle findings.

- Compose validator worker (1ce1a877): two shell validators only.
- Scanner worker (3613f3ee): Python checker only. Both use GPT-6.2-Sol.
- Parent: CI, dependency integration, storage harness, evidence and acceptance.
- Runtime decision: compare control and disrupted schedules with the same
  role, VM and synthetic data. Require an observed source switch, interrupted
  persistent option change, unavailable export at startup, and healthy
  cross-container reads before and after disruption. Check actual mount IDs,
  live flags, hidden local data, export bytes and retained consumer identities.
  One directed control and fault per scenario; not a timing benchmark or proof
  about TrueNAS. Missing observations are inconclusive.
- Follow-up results: 35/35 unchanged [local tests](../../tests/properties/README.md)
  passed, up from 25/35. Two fresh Ubuntu guests running Docker CE 29.10.2
  produced the same [lab results](../../tests/storage/README.md): two cases
  passed, three failed with no fixture errors. The reports cover local
  fallback without autofs, stale live flags after replay and remount of a
  replacement source. All three assertions remain active outside CI.

## Open Questions

No external reference reply was recorded. See [evaluation](evaluation/synthesis.md)
for the deferred integration scope.
