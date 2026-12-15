---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Home-infra: changes cross several independent controllers

This repository configures a homelab, not an application server. The system
under test is its own reconciliation logic and the deployment checks around
it. Third-party applications are consumers, not implementations to fuzz.

## Request and state paths

- **Architecture and product.** `README.md` and `network/inventory.yaml` link
  Proxmox guests, TrueNAS storage, the Docker VM and a normally stopped UniFi
  controller. Root Terraform and `terraform/network` have separate local state;
  Ansible applies host and RouterOS roles. A clean plan is not evidence about
  Compose services. No Terraform state or deployment credentials are needed here.
- **Storage and concurrency.** In `ansible/roles/docker-host/tasks/storage.yaml`,
  retired entries are removed *before* the source guard. Two findmnt loops then
  sample live state and fstab at different times. A later mount uses the saved
  return code; remount selection uses aggregate fstab change. Idle expiry, a
  second operator or an interrupted play can separate observation from action.
  Compare exact source, target and type, not only command success.
- **Boot and recovery.** Defaults specify five mounts, NFSv4.2, hard mounts,
  a 240-second mount-job timeout and 600-second idle timeout. These are not
  application I/O bounds. Commit `df6bb41a` replaced RequiresMountsFor with
  Wants and After to avoid stop propagation. Test ordering, daemon continuity
  and usable storage separately: a settled job need not be a successful mount.
- **Deployment and persistence.** Ansible deploys `docker/init` including
  Traefik and Portainer. Portainer redeploys application Git trees; the
  inventory lists 12 paths. Nextcloud web and cron share an NFS data bind
  while app code and databases use other volumes. A healthy endpoint or a
  running Compose project is not evidence of the data path or Git revision.
  See `docs/docker-deployment.md` and `docker/nextcloud/README.md`.
- **Integrations.** External DNS, image pulls, the hypervisor, systemd and
  storage availability can fail independently. For example, redeploy can
  replace checkout files while a container retains an old bind. Test
  application-visible bytes, not just paths on the host. Do not infer
  Portainer ownership from Compose project labels.

## Existing evidence and gaps

`.github/workflows/_quality-gate.yaml` runs shell checks on raw and rendered
Compose, a source-only drift comparison, local Ansible plays and repository
lint. The fake findmnt script supplies selected states, not a changing
namespace. Startup fixtures inspect rendered directives. The version play
uses ten examples. None simulates a boot or NFS outage.

Commit `86d65282` quoted an entire condition containing a colon-space;
`af26a4cc` added flat negative fixtures. Check nested tasks and both assert
spellings. The handwritten comment scanners in `scripts/check-comments.py`
have sample fixtures but separate rules for interpolation, multiline syntax
and file type. A proposal rejected for ordinary literal data is also a failure.

## Assumptions

The scope question has no recorded reply. Research uses tracked sources and
local history, not the untracked plan or external incident reports. Storage,
deployment and validation were examined independently. This is targeted
research, not an audit of provider internals or service implementations.

## Open Questions

Is a disposable Linux environment with real mount namespaces available for
runtime checks? Until then the catalog distinguishes policy from behaviour.
