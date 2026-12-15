---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Implementability

## Prioritized findings

1. **Runtime topology (all six VM properties):** The topology is a proposal, not a runnable environment. First qualify a disposable Linux VM with real systemd and Docker, an independently reachable NFSv4.2 peer, and a driver/control path that survives a storage-only partition. Use the separate Git/Portainer variant for checkout. A plain Compose replacement cannot prove host boot or mount behavior. The assertion scan found no SDK hooks; VM evidence collection and SDK reporting are both new work.
2. **P0 `guard-through-mutation`:** `storage.yaml:47–95` decides from saved `findmnt` results. Task-level snapshots can miss a source switch or a brief replacement. Barrier after inspection; acknowledge the second export's identity in the same mount namespace before releasing the role. Record refusal or the actual mutation boundary and mount IDs; a full per-action claim needs a host-side probe at that boundary, not just an Ansible callback.
3. **P0 `export-only-writes`:** The Nextcloud bind shape is reproducible, but a hard-NFS write can block before close and a host-path read can resolve to the mounted export. Qualify the pinned local-directory view with a control marker; keep an independent export reader and an out-of-band operation ledger. Inspect the local view even for failed or pending writes; report missing close/recovery observations separately, not as clean runs.
4. **P1 `mount-replay-converges`:** `storage.yaml:50–95` gates remount on this play's aggregate fstab change. First prove one option change takes effect live in an uninterrupted control; stop after that target's fstab change but before remount, confirm the old live option, then replay without unrelated fstab edits that could trigger remount. Observe both fstab and kernel flags.
5. **P1 `idle-expiry-continuity` / `failed-job-progress`:** The SUT analysis records 600 s idle and 240 s mount-job settings, not I/O or timeline bounds. Subscribe before expiry/boot; release mount pins for expiry, and fence the failed-job case by boot and job IDs. Collect daemon InvocationID/stop events and a version query as appropriate; missing events are inconclusive. Measure isolated controls before choosing a timeline or shorter fixture settings.
6. **P1 `checkout-refresh`:** `docs/docker-deployment.md:28–43` relies on stable-parent bind and Force redeployment off. Require two local revisions, a confirmed completed redeploy and the same reader container ID, then freshly open the marker. A recreated reader or a host-only marker cannot establish the claimed behavior.

## Passes (static feasibility)

- `mount-source-identity`, `idle-backing-identity`, `boot-unit-dependencies`: synthetic registered results can feed the actual Ansible assert/render path. Read per-index verdicts and rendered unit text; this does not require systemd or prove live behavior.
- `inventory-path-difference`, `inventory-row-integrity`, `nfs-bind-propagation`, `checkout-bind-ownership`: run source-only drift and raw Compose validators on generated disposable trees; exit status and diagnostics are observable without Docker.
- `condition-diagnostics`, `literal-comment-boundaries`, `line-policy-scope`, `release-floor-selection`, `service-field-selection`: checker functions/CLI and localhost expressions expose outputs. Use the policy function for `line-policy-scope` (explicit-file CLI skips that policy); no router needed.

## Assumptions

- Static evaluation of the catalog, topology, evidence and selected tracked source only. Synthetic fixtures and unchanged repository logic unless a probe is explicitly identified; no external scope reply or runtime validation.

## Open Questions

- Can the hosted environment support the VM/kernel and independent fault/control paths, or must all six checks run on isolated VMs outside it?
- Can the workload reliably capture mount mutation, stop between persistence/remount, and witness job failure/idle expiry within measured budgets? Can pinned Portainer redeploy locally without recreating the reader? The VM entries' `None` does not resolve these prerequisites.
