---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Property catalog

Priorities: P0 risks wrong storage or data placement; P1 affects service
continuity, deployment or verification; P2 covers compatibility and lint.
Each slug links to evidence. Hegel checks 18 local contracts; the 10 VM
entries describe runtime experiments. The [disposable lab](../../tests/storage/README.md)
now exercises four hypotheses; the other windows remain proposals.
Use the slug as the SDK message
for each VM property (append the window name for each reachability event).
For Hegel, Always describes the oracle, not a request to spend hosted compute.
These are requirements to challenge, not claims of success. See
[relationships](property-relationships.md) and [topology](deployment-topology.md).

## Runtime — placement and recovery across controllers

### [export-only-writes](properties/export-only-writes.md) — P0 · VM

Successful workload writes reach the intended export, never the hidden local directory. Locally misplaced uploads disappear when the mount returns.

- **Safety · Always** (every decision or event must agree): No attempted operation leaves a marker in the pinned local view; every successful close yields exact bytes on the intended export after recovery.
- **Fault window:** Partition NFS before bind creation and during idle expiry.
- **Open Questions:** None.

### [guard-through-mutation](properties/guard-through-mutation.md) — P0 · VM

A source change after inspection cannot cause an unexpected mount to be replaced. A snapshot can become stale before it is used.

- **Safety · Always** (every decision or event must agree): At each mount action, current identity equals the approved snapshot or the action was refused without replacing the new source.
- **Fault window:** Pause between inspection and mutation; activate a different synthetic export.
- **Open Questions:** None.

### [mount-replay-converges](properties/mount-replay-converges.md) — P1 · VM

A fresh play after interruption can reconcile a persisted but unapplied mount option. A successful replay can hide stale kernel state.

- **Liveness · Sometimes** (one witnessed recovery demonstrates progress, not a deadline for every run): After interrupting between persistence and remount, observe a completed replay with desired fstab and effective live option on the same target.
- **Fault window:** Terminate the play explicitly, restore the export, then rerun in a quiet period.
- **Open Questions:** None.

### [idle-expiry-continuity](properties/idle-expiry-continuity.md) — P1 · VM

An idle mount expiring by itself must not stop Docker. Stopping the daemon interrupts unrelated stacks.

- **Safety · Always** (every decision or event must agree): Across confirmed idle unmount, the daemon invocation ID is unchanged and the stop-event history is empty.
- **Fault window:** Release readers, observe expiry, then access the share again. Exclude injected daemon restarts.
- **Open Questions:** None.

### [failed-job-progress](properties/failed-job-progress.md) — P1 · VM

Docker can start once a requested mount job has failed. Unrelated services should not wait forever for one export.

- **Liveness · Sometimes** (one witnessed recovery demonstrates progress, not a deadline for every run): Observe a failed job followed by an active daemon answering a local version query in that boot.
- **Fault window:** Boot with one unavailable export; let the job finish before the quiet observation.
- **Open Questions:** None.

### [checkout-refresh](properties/checkout-refresh.md) — P1 · VM

Every fresh open after a completed redeploy in the unchanged reader must return the deployed revision. Old configuration can outlive a deployment.

- **Safety · Always** (every decision or event must agree): After replacement and successful redeploy, a fresh open in the unchanged container returns the new revision marker.
- **Fault window:** Replace the checkout while the consumer is running; reopen after completion.
- **Open Questions:** None.

### [shared-export-recovery](properties/shared-export-recovery.md) — P0 · VM

Two existing consumers regain a shared view after export recovery. A working daemon can still leave the application unusable.

- **Liveness · Sometimes** (one witnessed recovery demonstrates progress, not a deadline for every run): After healing, a new writer marker is read byte-for-byte through a second container and the export, with no local copy.
- **Fault window:** Interrupt one of two exports; keep the other available as a control.
- **Open Questions:** Can the runtime provide independently faultable endpoints and verify the untouched control throughout the outage?

### [boot-job-order](properties/boot-job-order.md) — P1 · VM

Docker activation follows settlement of every requested mount job. One early job completion cannot stand for all mounts.

- **Safety · Always** (every decision or event must agree): In the same boot compare daemon startup against the last success or failure event for the requested job IDs.
- **Fault window:** Mix slow, failed and successful exports during one startup.
- **Open Questions:** None.

### [replay-effective-state](properties/replay-effective-state.md) — P1 · VM

Every successful replay applies intended state to every active mount. A single successful recovery does not exclude silent divergence on other runs.

- **Safety · Always** (every decision or event must agree): Check desired fstab rows and effective live flags on all active targets, exact retired-row removal and unrelated rows unchanged.
- **Fault window:** Interrupt before and after retirement, persistence and remount, then reconcile without competing changes.
- **Open Questions:** None.

### [reconciliation-windows](properties/reconciliation-windows.md) — P1 · VM

Reach each targeted transition before interpreting safety results. A clean run without an interleaving is not coverage.

- **Reachability · Reachable** (the event itself is the goal): Emit separate Reachable events for post-persist interruption, switched source, mixed boot outcomes, confirmed expiry and export loss during bind creation.
- **Fault window:** Use directed barriers first, then vary delays.
- **Open Questions:** None.

## Storage decisions — what the host role authorizes

### [mount-source-identity](properties/mount-source-identity.md) — P0 · Hegel

The guard accepts absent targets and matching active NFS, but not other active filesystems or sources. An incorrect decision could approve the wrong storage.

- **Safety · Always** (every decision or event must agree): Compare the verdict per loop index to the generated mount identity, including nfs and nfs4.
- **Generated variation:** Permute neighbours and change stale fstab independently.
- **Open Questions:** None.

### [idle-backing-identity](properties/idle-backing-identity.md) — P0 · Hegel

Only an idle systemd automount backed by the desired NFS export passes. An idle automount hides its backing source.

- **Safety · Always** (every decision or event must agree): Compare the idle verdict with owner, fstab return code, filesystem and exact source identity.
- **Generated variation:** Mix stale, missing and matching configured rows among other mounts.
- **Open Questions:** None.

### [boot-unit-dependencies](properties/boot-unit-dependencies.md) — P1 · Hegel

The rendered unit requests and orders every mount without stop propagation. A missing dependency changes boot behaviour.

- **Safety · Always** (every decision or event must agree): Compare both mount dependency lists with generated escaped unit outputs and reject Requires, RequiresMountsFor, BindsTo and PartOf.
- **Generated variation:** Vary empty, reordered and expanded lists before a reload.
- **Open Questions:** None.

### [mount-probe-status](properties/mount-probe-status.md) — P1 · Hegel

Both findmnt tasks must apply the role’s declared return-code policy. This does not establish that a real status 1 always means absence.

- **Safety · Always** (every decision or event must agree): For each of the live and configured probes, failed_when must reject every command status except 0 and 1.
- **Generated variation:** Vary probe and return code independently of filesystem state.
- **Open Questions:** None.

### [nextcloud-storage-join](properties/nextcloud-storage-join.md) — P0 · Hegel

Web and cron paths must resolve through the managed mount to the same intended dataset. Successful mount and bind checks in isolation do not catch a one-sided path change.

- **Safety · Always** (every decision or event must agree): For each synthetic NAS address and relative data path, compare both resolved destinations with that NAS plus /mnt/slow/owncloud/nextcloud-data and the suffix.
- **Generated variation:** Vary the NAS endpoint and path components without touching the real inventory.
- **Open Questions:** None.

## Compose — what can be restored and rebound

### [inventory-path-difference](properties/inventory-path-difference.md) — P1 · Hegel

Source-only drift reflects exactly the difference between inventory and application files. A stack can disappear from restore instructions.

- **Safety · Always** (every decision or event must agree): For unique complete rows require status 0 on equality, otherwise 1 with both directional path sets exact.
- **Generated variation:** Generate paired and interrupted adds/removals in either order.
- **Open Questions:** None.

### [inventory-row-integrity](properties/inventory-row-integrity.md) — P1 · Hegel

Each inventory row needs a nonempty, unique name and compose path. Set comparisons can hide duplicate ownership.

- **Safety · Always** (every decision or event must agree): For missing, empty or duplicated fields require status 2 and the relevant diagnostic before set comparison.
- **Generated variation:** Vary row position and collisions independently of file presence.
- **Open Questions:** None.

### [nfs-bind-propagation](properties/nfs-bind-propagation.md) — P1 · Hegel

Literal NFS sources under /mnt/ require long bind syntax and rslave. Wrong propagation can hide a remount from an application.

- **Safety · Always** (every decision or event must agree): Check status and service-specific errors for short and long forms with missing, correct or different propagation.
- **Generated variation:** Change a single mount among otherwise valid volumes.
- **Open Questions:** None.

### [checkout-bind-ownership](properties/checkout-bind-ownership.md) — P1 · Hegel

Application stacks cannot use relative binds; init may. Relative binds can retain an old checkout.

- **Safety · Always** (every decision or event must agree): For both syntaxes compare status and affected services with ownership and relative source category.
- **Generated variation:** Alternate stack owner and read-only flags across checkout revisions.
- **Open Questions:** None.

### [inventory-file-kind](properties/inventory-file-kind.md) — P1 · Hegel

Only a Compose file can satisfy an inventory entry. The path alone cannot be deployed.

- **Safety · Always** (every decision or event must agree): A directory at a declared compose.yml path counts as a missing file, never as a successful match.
- **Generated variation:** Replace a regular file with a same-name directory during a checkout change.
- **Open Questions:** None.

### [mount-scan-completeness](properties/mount-scan-completeness.md) — P1 · Hegel

An incomplete mount scan must not report a clean tree. An empty result is not a completed inspection.

- **Safety · Always** (every decision or event must agree): On unreadable input to the YAML parser or a missing Docker root require failure and no success banner.
- **Generated variation:** Truncate a file mid-update or remove the scanned root.
- **Open Questions:** None.

### [running-project-difference](properties/running-project-difference.md) — P1 · Hegel

The live comparison reports distinct missing and extra application projects. Missing deployments can be hidden by partial restores.

- **Safety · Always** (every decision or event must agree): Compare both reported sets against injected project labels after removing blank rows, duplicates and init.
- **Generated variation:** Permute rows and remove only the last container of a project.
- **Open Questions:** None.

## Configuration — what the repository gates accept

### [condition-diagnostics](properties/condition-diagnostics.md) — P1 · Hegel

Each invalid assert or when member is reported once at its task, field and index. A YAML mapping may otherwise reach runtime as a condition.

- **Safety · Always** (every decision or event must agree): Compare the diagnostic multiset to generated non-string, non-boolean entries across supported containers and both assert keys.
- **Generated variation:** Move tasks through handlers and nested recovery blocks; quote a colon-space expression.
- **Open Questions:** None.

### [release-floor-selection](properties/release-floor-selection.md) — P1 · Hegel

Numeric RouterOS release classification respects the two configured release floors. An incorrect classification changes post-apply verification.

- **Safety · Always** (every decision or event must agree): Compare the actual flag with a numeric tuple oracle for the long-term minor and the stable floor.
- **Generated variation:** Generate exact boundaries, neighbouring patches, later minors and channel labels.
- **Open Questions:** None.

### [service-field-selection](properties/service-field-selection.md) — P2 · Hegel

The service field switches independently at 7.24. The role constructs different payload keys across versions.

- **Safety · Always** (every decision or event must agree): Compare the derived string with address below 7.24 and available-from at and above it.
- **Generated variation:** Vary patch, omitted patch and suffix independently of the release decision.
- **Open Questions:** None.

### [literal-comment-boundaries](properties/literal-comment-boundaries.md) — P2 · Hegel

Literal markers are data; actual prohibited comments produce exact line diagnostics. A false rejection blocks a valid configuration; a missed line loses the policy signal.

- **Safety · Always** (every decision or event must agree): Compare reported line numbers and kinds against generated literal and comment spans in each supported syntax.
- **Generated variation:** Vary interpolation, delimiters, escaping, multiline boundaries and trailing comments.
- **Open Questions:** None.

### [line-policy-scope](properties/line-policy-scope.md) — P2 · Hegel

Issue references and suppression checks respect line and path scope. An unrelated line should not silence a policy error.

- **Safety · Always** (every decision or event must agree): Compare diagnostic kind and line with generated linked and unlinked markers and exempt paths.
- **Generated variation:** Move a link to the next line or move a directive across fixture boundaries.
- **Open Questions:** None.

### [comment-cli-agreement](properties/comment-cli-agreement.md) — P2 · Hegel

On eligible files without other policy triggers, explicit and tracked-file scans must agree. Local and repository-wide checks should not disagree on the same text.

- **Safety · Always** (every decision or event must agree): Compare both CLI statuses and ordered diagnostics against the generated comment lines in a disposable Git index.
- **Generated variation:** Change extension, comment positions and URL-only exemptions.
- **Open Questions:** None.

## Assumptions

Local observations do not establish runtime safety. Runtime placement and
replay are inferred operational requirements. For assertion semantics see
[the SDK guide](https://antithesis.com/docs/reference/sdk/define_test_properties/).

## Open Questions

No external scope reply yet. Runtime feasibility is tracked in the topology.
