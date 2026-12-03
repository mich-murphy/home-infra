# Platform decisions (W1 research, 2026-12-03)

<!-- markdownlint-disable MD013 -->

Research only. The coordinator makes the final calls. Every version and claim below was fetched on 2026-12-03 from the URL beside it. Anything not fetched is marked **unverified** and repeated in the list at the end.

Release data: `https://api.github.com/repos/<org>/<repo>/releases/latest` (GitHub API). Talos docs: `https://docs.siderolabs.com/talos/v1.14/...`.

## Summary

| Component | Choice | Pin | Source |
| --- | --- | --- | --- |
| Talos Linux | Stable, single node | v1.14.7 (default Kubernetes 1.37.1) | <https://api.github.com/repos/siderolabs/talos/releases/latest> |
| Machine config in Git | `talosctl gen config` plus patches, secrets bundle kept in 1Password | talosctl 1.14.7 | <https://docs.siderolabs.com/talos/v1.14/> |
| Cilium | CNI, KPR, L2 announcements, Gateway API | 1.20.5 (gate on dev-cluster Gateway test; fallback 1.20.3) | <https://api.github.com/repos/cilium/cilium/releases/latest> |
| Gateway API CRDs | Standard channel plus optional TCPRoute/UDPRoute | v1.6.3 (not 1.7.0) | <https://raw.githubusercontent.com/cilium/cilium/v1.20.5/Documentation/conf.py> |
| Cilium bootstrap | `helm install` in the bootstrap window, then Flux HelmRelease of the same name | n/a | <https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium.md> |
| Flux | Flux Operator `FluxInstance` | Flux 2.10.1, operator v0.64.0 | <https://api.github.com/repos/fluxcd/flux2/releases/latest> |
| External Secrets | `onepasswordSDK` provider | chart 2.15.0 (v2.15.0) | <https://api.github.com/repos/external-secrets/external-secrets/releases/latest> |
| cert-manager | Cloudflare DNS-01, API token | v1.21.3 | <https://api.github.com/repos/cert-manager/cert-manager/releases/latest> |
| App-state storage | local-path-provisioner on a Talos user volume | v0.0.38 | <https://api.github.com/repos/rancher/local-path-provisioner/releases/latest> |
| NFS | Static PVs, no CSI driver | none | <https://api.github.com/repos/kubernetes-csi/csi-driver-nfs/releases/latest> (v4.13.6, not used) |
| iGPU sharing | Intel device plugin `-shared-dev-num` | v0.37.3 | <https://api.github.com/repos/intel/intel-device-plugins-for-kubernetes/releases/latest> |
| Backup | Dump CronJobs for DBs; VolSync restic (Direct) for file volumes | VolSync v0.17.0 | <https://api.github.com/repos/backube/volsync/releases/latest> |
| Postgres | Plain StatefulSets, not CloudNativePG | (CNPG v1.30.2 rejected) | <https://api.github.com/repos/cloudnative-pg/cloudnative-pg/releases/latest> |
| Monitoring | Keep Beszel hub; agent coverage on Talos unverified | Beszel v0.21.2 | <https://api.github.com/repos/henrygd/beszel/releases/latest> |
| Pod security | Talos default (enforce baseline, warn/audit restricted) | n/a | <https://docs.siderolabs.com/kubernetes-guides/security/pod-security.md> |
| Renovate | `flux` + `kubernetes` (needs file patterns) + custom regex for Talos | Renovate 45.12.1 | <https://api.github.com/repos/renovatebot/renovate/releases/latest> |

## 1. Talos Linux

- **Version:** v1.14.7, published 2026-11-24 (<https://api.github.com/repos/siderolabs/talos/releases/latest>). The release notes list `kube-apiserver:v1.37.1` and `kubelet:v1.37.1`, so the default Kubernetes is **1.37.1**. The support matrix lists Kubernetes 1.37 to 1.33 for this release (<https://docs.siderolabs.com/talos/v1.14/getting-started/support-matrix.md>). Latest upstream Kubernetes is v1.37.3 (<https://api.github.com/repos/kubernetes/kubernetes/releases/latest>).
- **Memory:** control plane minimum 2 GiB, 2 cores, 10 GiB disk; recommended 4 GiB, 4 cores, 100 GiB (<https://docs.siderolabs.com/talos/v1.14/getting-started/system-requirements.md>). The Proxmox guide says 4 GB+ for control plane and ballooning disabled.
- **Config needed** (v1.14 uses multi-document config):
  - Schedule on the control plane: `KubeNodeConfig` with `taints: {node-role.kubernetes.io/control-plane: {$patch: delete}}`. Also delete label `node.kubernetes.io/exclude-from-external-load-balancers`, which matters for load balancers (<https://docs.siderolabs.com/talos/v1.14/deploy-and-manage-workloads/workloads-on-controlplane.md>).
  - CNI none: from v1.14 delete the Flannel document (`apiVersion: v1alpha1`, `kind: KubeFlannelCNIConfig`, `$patch: delete`). The old `cluster.network.cni.name: none` is for versions before 1.14. Kube-proxy off: `kind: KubeProxyConfig`, `enabled: false` (<https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium.md>).
  - Second disk: `UserVolumeConfig` (`name: local-path-provisioner`, `provisioning.diskSelector.match: "!system_disk"`, `minSize`/`maxSize`). It mounts at `/var/mnt/<name>` and is passed into the kubelet (<https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/storage-and-disk-management/disk-management/user.md>, <https://docs.siderolabs.com/kubernetes-guides/csi/local-storage.md>).
  - Proxmox VM: UEFI (`ovmf`), `q35`, CPU `host`, VirtIO SCSI (**not** "VirtIO SCSI Single", it hangs bootstrap, talos issue 11173), NIC model `virtio`, ballooning off, QEMU agent enabled only if the extension is in the image (<https://docs.siderolabs.com/talos/v1.14/platform-specific-installations/virtualized-platforms/proxmox.md>).
  - Extensions exist in `siderolabs/extensions`: `drm/i915`, `firmware/intel-ucode`, `guest-agents/qemu-guest-agent`, `storage/nfs-utils` (<https://github.com/siderolabs/extensions>, directory listing fetched via API). Schematic URL shape: `https://factory.talos.dev/image/<schematicID>/v1.14.7/metal-amd64.iso`, installer `factory.talos.dev/metal-installer/<id>:v1.14.7` (Proxmox guide above). The schematic ID must be recomputed; the old `97349bd8...` was not re-derived here (**unverified** it is still valid for 1.14.7).
  - Static network on the virtio NIC: `LinkConfig`/address documents exist in v1.14 (`reference/configuration/network/linkconfig` returned 200), but I did not read their schema. **Unverified**: exact YAML. W3's spike or the reference page should settle it. The legacy `machine.network.interfaces` form is also **unverified** for 1.14.
- **Default PSA** is applied by Talos (see section 13).

## 2. Machine config in Git

**Recommend `talosctl gen config` plus patch files.** It is upstream, needs no extra tool, and the patches (network, user volume, node taints, CNI none, inline nothing) contain no secrets. Run `talosctl gen secrets -o secrets.yaml` once, store the file in 1Password (vault `kubernetes`), and regenerate configs from it at apply time with `--with-secrets`. Never commit `secrets.yaml` or generated `controlplane.yaml` (the generated file embeds the CA keys). `--with-secrets` is from my memory of the CLI: **unverified**, check `talosctl gen config --help` on 1.14.7.

Alternatives: talhelper v3.1.17 (<https://api.github.com/repos/budimanjojo/talhelper/releases/latest>) adds a cluster YAML and SOPS-encrypted secrets; useful for many nodes, extra tooling for one. Its secrets story was not read (**unverified**). Talos Terraform provider's latest is `v0.13.0-alpha.3` (<https://api.github.com/repos/siderolabs/terraform-provider-talos/releases/latest>), an alpha; it also keeps secrets in Terraform state. Rejected: pre-release, state holds secrets.

## 3. Cilium

- **Version:** v1.20.5 (2026-11-17); 1.19.11 is the newest 1.19 (<https://api.github.com/repos/cilium/cilium/releases/latest>, `/releases`).
- **Issue #46010:** "Cilium 1.19.x with kubeProxyReplacement=true kills Talos host networking". Affected versions "equal or higher than v1.19.3 and lower than v1.20.0". State: closed 2026-06-05. A maintainer says the fix was backported to 1.19; the v1.19.5 notes contain "Fix bug that would disrupt node connectivity when ClusterIP/LoadBalancer VIPs overlapped with node-local IP addresses (PR 45572)"; a reporter confirmed 1.19.5 fixed it (<https://github.com/cilium/cilium/issues/46010>, <https://api.github.com/repos/cilium/cilium/releases/tags/v1.19.5>). One reporter still saw it with IPsec on 1.19.4 (a separate issue was suggested). **So the handover's "do not bump to 1.19.x" is stale, and 1.20.x is outside the reported range.** I did not test it.
- **New open problems on current releases (single reporter each, unconfirmed by maintainers):**
  - #50179: after upgrading 1.20.3 to 1.20.4/1.20.5, standalone `cilium-envoy` never becomes ready (`envoy-xds-mode=ads`, UNIMPLEMENTED), all Gateway listeners refuse connections; rollback to 1.20.3 fixes it. Maintainers say the cause is not worked out (<https://github.com/cilium/cilium/issues/50179>).
  - #48420: on Talos, socket-LB cgroup BPF links can be pinned to a dying cgroup at bootstrap, breaking ClusterIP access from the host netns. Open (<https://github.com/cilium/cilium/issues/48420>).
  - #50226: deleting L2-announced Services leaks leases (<https://github.com/cilium/cilium/issues/50226>).
  - **Recommendation:** pin 1.20.5 only if the dev-cluster (W3) Gateway smoke test passes; otherwise 1.20.3 (reporter says works; Gateway API version for 1.20.3 **unverified**) or 1.19.11.
- **Talos-documented Helm values (KPR, no kube-proxy)** (<https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium.md>):

  ```yaml
  ipam: {mode: kubernetes}
  kubeProxyReplacement: true
  k8sServiceHost: localhost
  k8sServicePort: 7445          # KubePrism
  securityContext:
    capabilities:
      ciliumAgent: [CHOWN, KILL, NET_ADMIN, NET_RAW, IPC_LOCK, SYS_ADMIN, SYS_RESOURCE, DAC_OVERRIDE, FOWNER, SETGID, SETUID]
      cleanCiliumState: [NET_ADMIN, SYS_ADMIN, SYS_RESOURCE]
  cgroup: {autoMount: {enabled: false}, hostRoot: /sys/fs/cgroup}
  # Gateway API variant adds:
  gatewayAPI: {enabled: true, enableAlpn: true, enableAppProtocol: true}
  ```

  Add `l2announcements.enabled: true` plus `k8sClientRateLimit.qps/burst` (the L2 doc requires sizing them) (<https://raw.githubusercontent.com/cilium/cilium/v1.20.5/Documentation/network/l2-announcements.rst>). The NIC must be in Cilium's `devices` set. Default `values.yaml` has `hubble.enabled: true`, relay and UI `false` (v1.20.5 `values.yaml`).
- **Gateway API version:** Cilium 1.20.5 docs build against **v1.6.3** (`gateway_api_version = 'v1.6.3'` in `Documentation/conf.py`; go.mod also v1.6.3). Latest upstream is v1.7.0 (<https://api.github.com/repos/kubernetes-sigs/gateway-api/releases/latest>); do not use it. Standard channel is enough; experimental only for experimental features. Required CRDs: gatewayclasses, gateways, httproutes, referencegrants, grpcroutes, backendtlspolicies, tlsroutes. TCPRoute, UDPRoute and ListenerSet are optional; without their CRDs Cilium disables them (<https://raw.githubusercontent.com/cilium/cilium/v1.20.5/Documentation/network/servicemesh/gateway-api/installation.rst>). The doc says review the v1.6.1 and TLSRoute notes in the upgrade guide before updating.
- **LB IPAM + L2:** `CiliumLoadBalancerIPPool` with `spec.blocks` (cidr or start/stop) and optional `serviceSelector` (<https://raw.githubusercontent.com/cilium/cilium/v1.20.5/Documentation/network/lb-ipam.rst>); `CiliumL2AnnouncementPolicy` with `interfaces` (regex list), `externalIPs`, `loadBalancerIPs`, optional `nodeSelector` and lease tuning (L2 doc above). A Gateway can request a fixed address with `spec.addresses[type: IPAddress]`, which works with LB IPAM (`gateway-api/addresses.rst`).
- **Can Gateway API express the three needs?**
  - *Source-IP allow-list per route:* **not in Gateway API itself** (no such field in the Cilium-supported resource list). Cilium docs say Envoy gets the special `ingress` identity and policy applies before and after Envoy; by default policy uses the client source IP, and traffic from outside is `world` (<https://raw.githubusercontent.com/cilium/cilium/v1.20.5/Documentation/network/servicemesh/ingress-reference.rst>). So a CiliumNetworkPolicy with CIDR rules is the likely route, but it is per Gateway/Envoy, not per route. Exact manifest **unverified**.
  - *TCP/UDP for qBittorrent 25565:* TCPRoute/UDPRoute are supported if the CRDs are installed. Simpler and lower risk: a plain `Service type: LoadBalancer` with one LB-IPAM address, TCP and UDP ports. No Gateway needed. (Mixed-protocol Service behaviour with Cilium: **unverified**.)
  - *TLS with a cert-manager wildcard:* yes, standard Gateway listener `tls.certificateRefs` pointing at the Secret that a cert-manager `Certificate` writes (see section 7).
- **Hubble:** no official idle-memory figure found. Recommend `hubble.enabled: false` (or leave agent-side only and no relay/UI) until needed. Figure **unverified**.

## 4. Cilium before Flux exists

Talos docs list four Helm variants (CLI install, inline manifest, manifest apply, hosted) and call **inline manifest** "recommended for production", but note Talos only creates missing resources from inline manifests and never updates or deletes them (<https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium.md>). A raw inline manifest is not a Helm release, so Flux's HelmRelease cannot adopt it as an upgrade.

**Recommend:** `helm install cilium cilium/cilium --version <pin> -n kube-system -f values.yaml` during the bootstrap window (the Talos docs say you have about 10 minutes before the node gives up), with the same values file that the Flux HelmRelease uses (single copy, e.g. read by a small helmfile or `--values` from the HelmRelease's values). Then Flux reconciles a HelmRelease with the same release name and namespace and takes over upgrades. That Flux adopts an existing Helm release by name is how helm-controller works from my knowledge but I did not fetch a doc statement: **unverified**; test it in the dev cluster. Install Gateway API CRDs first when installing with the Gateway option (Talos doc). The earlier helmfile approach is a wrapper over the same step.

## 5. Flux

- **Version:** Flux v2.10.1 (2026-11-20) (<https://api.github.com/repos/fluxcd/flux2/releases/latest>). Flux Operator v0.64.0 (2026-11-26) (<https://api.github.com/repos/controlplaneio-fluxcd/flux-operator/releases/latest>).
- **Bootstrap vs Operator:** the Flux installation docs describe both as supported paths; the operator is "an alternative to the Flux CLI bootstrap" (<https://fluxcd.io/flux/installation/>). `flux bootstrap github` pushes manifests to the repo and needs credentials with write access (PAT, deploy key, or GitHub App) (<https://fluxcd.io/flux/installation/bootstrap/github/>). `FluxInstance.spec.sync` takes `kind: GitRepository`, an HTTPS `url`, `ref`, `path`, and `pullSecret` is **optional** (<https://github.com/controlplaneio-fluxcd/flux-operator/blob/main/docs/api/v1/fluxinstance.md>). **Recommend the Operator** for a public repo with no credential and no write-back to Git. Cost: one extra operator pod (memory **unverified**). Size `small` is documented for limited-resource clusters; kustomize/helm controller limits 512Mi (limits, not idle) (same file). Alternative with no operator: `flux install` plus a hand-applied `GitRepository` and `Kustomization`. It works but loses self-management (not checked in docs, **unverified** that this path is documented as supported).
- **Layout** (<https://raw.githubusercontent.com/fluxcd/website/main/content/en/flux/guides/repository-structure.md>): monorepo `apps/`, `infrastructure/`, `clusters/<name>/`; "separation between apps and infrastructure makes it possible to define the order" (infrastructure first, then apps); example repo `fluxcd/flux2-kustomize-helm-example`. Use one `clusters/prod` with Kustomizations `crds` then `controllers` then `configs` then `apps`, each with `dependsOn`.
- **`dependsOn`, `healthChecks`, `wait`, `prune`:** I could not extract the Kustomization doc text (my greps failed). The fields exist in the `Kustomization` API; the recommended usage (`wait: true`, `prune: true`, `healthChecks` for controllers) is **unverified** against the docs this session.
- **CRD ordering:** Flux docs: Helm installs CRDs from a chart but "has no native support for upgrading CRDs"; HelmRelease `install.crds` and `upgrade.crds` accept `Skip`, `Create` (default), `CreateReplace`; the example sets `upgrade.crds: CreateReplace` (<https://fluxcd.io/flux/components/helm/helmreleases/>, <https://fluxcd.io/flux/guides/helmreleases/>). Pattern: put CRD-only things (Gateway API CRDs) in their own Kustomization that others `dependsOn`, and set `CreateReplace` on charts that ship CRDs.

## 6. External Secrets Operator

- **Version:** chart `2.15.0`, release v2.15.0 (2026-11-10) (<https://api.github.com/repos/external-secrets/external-secrets/releases/latest>). Chart defaults leave `resources` empty (v2.15.0 `values.yaml`); no idle memory documented (**unverified**). Three deployments (controller, webhook, cert-controller).
- **SDK vs Connect:** the SDK provider needs no Connect server ("much better user experience ... without the need of the connect server") (<https://external-secrets.io/latest/provider/1password-sdk/>). Connect provider needs `connectHost` plus a Connect server deployment (<https://external-secrets.io/latest/provider/1password-automation/>). **Recommend SDK.** The page header says "You're not viewing the latest version"; I did not compare it with the v2.15.0 tag docs.
- **Config:** a `SecretStore` is **per vault** (so `kubernetes` and `homelab` need two stores, or two `ClusterSecretStore`s); `provider.onepasswordSDK.vault`, `auth.serviceAccountSecretRef{name,key}`, optional `integrationInfo`. Item fields must have unique labels or an error is thrown. Key format `<item>/[section/]<field>`. Optional `cache: {ttl: 5m, maxSize: 100}`, marked **experimental** (same page).
- **Rate limits** (<https://developer.1password.com/docs/service-accounts/rate-limits/>): hourly, per token: Business 10,000 read / 1,000 write; Teams/Families/personal 1,000 read / 100 write. Daily, per 1Password account (all service accounts): Business 50,000; Teams 5,000; personal/Families 1,000. Which plan the `xportal` account has: **unverified**. How many API calls one ExternalSecret refresh makes: **unverified**. Safe choice: `refreshInterval: 1h` and the store cache, then count: N ExternalSecrets times 24 refreshes per day must sit well below the daily cap (on Teams, 5,000/day allows roughly 200 single-call secrets at 1h).
- **Bootstrap secret:** the one Secret (`serviceAccountSecretRef` target) is created by hand from `op` into namespace `external-secrets`, e.g. `op read ... | kubectl create secret generic ... --from-file=token=/dev/stdin`; never in Git. Don't store it via Flux/SOPS. Exact command is mine, not from a doc.

## 7. cert-manager

- **Version:** v1.21.3 (2026-10-23) (<https://api.github.com/repos/cert-manager/cert-manager/releases/latest>).
- **Gateway API:** the docs enable it with `--set config.gatewayAPI.enabled=true` (Helm) and annotate the Gateway with `cert-manager.io/issuer` or `cert-manager.io/cluster-issuer`; ListenerSet support is in v1.20+ (<https://raw.githubusercontent.com/cert-manager/website/master/content/docs/usage/gateway.md>). The handover used `config.enableGatewayAPI`; this doc says `config.gatewayAPI.enabled`. Use the new key and verify on the dev cluster. Chart CRD values: `crds.enabled` default false, `crds.keep` true (v1.21.3 `values.yaml`), so set `crds.enabled: true`. For a wildcard, a **explicit `Certificate`** in the Gateway namespace referenced by the listener is simpler than annotations (my judgement).
- **Cloudflare DNS-01:** API Tokens recommended; permissions `Zone - DNS - Edit` and `Zone - Zone - Read`, zone resources all zones (or the one zone); Secret key `api-token`; Issuer solver `dns01.cloudflare.apiTokenSecretRef` (<https://raw.githubusercontent.com/cert-manager/website/master/content/docs/configuration/acme/dns01/cloudflare.md>). The Secret should come from ESO.

## 8. Storage for app state

**Recommend Rancher local-path-provisioner v0.0.38** (2026-12-02) (<https://api.github.com/repos/rancher/local-path-provisioner/releases/latest>). It is the option Talos documents, using a `UserVolumeConfig` and a `nodePathMap` of `/var/mnt/local-path-provisioner` (<https://docs.siderolabs.com/kubernetes-guides/csi/local-storage.md>; the doc's example pins v0.0.31). Alternative: OpenEBS dynamic-localpv-provisioner v4.6.0 (<https://api.github.com/repos/openebs/dynamic-localpv-provisioner/releases/latest>), more chart options and an analytics component in its changelog; not in Talos docs. Idle memory for either: **unverified** (neither README states it). Also **unverified**: both need a namespace allowing hostPath helper pods (baseline PSA forbids hostPath by my knowledge, so label that namespace `privileged`). Neither enforces quotas or snapshots.

## 9. NFS

**Static PVs.** For a fixed set of exports, a CSI controller adds pods and memory for nothing; csi-driver-nfs is v4.13.6 (<https://api.github.com/repos/kubernetes-csi/csi-driver-nfs/releases/latest>) if dynamic subdirs are ever wanted. Use PV `mountOptions: [nfsvers=4.2, ...]`. Talos: the `nfs-utils` extension README says it provides `rpcbind` and `rpc.statd` for **NFSv3** locking (<https://raw.githubusercontent.com/siderolabs/extensions/main/storage/nfs-utils/README.md>). Whether NFSv4.2 mounts need any extension: **unverified** (I expect none, because the kernel client does the work, but I did not find a Talos doc). Prove on the dev/prod VM with one mount.

## 10. Intel iGPU sharing

- **Recommend the Intel device plugin v0.37.3** (2026-12-01) with `-shared-dev-num=N` (default 1; >1 is for "media transcode/analytics") (<https://raw.githubusercontent.com/intel/intel-device-plugins-for-kubernetes/v0.37.3/cmd/gpu_plugin/README.md>). It deploys via NFD labels or a custom node selector. Three consumers means `N>=3`.
- **DRA:** Intel resource driver `gpu-v0.12.1` is marked "beta / non-production software, do not use on production clusters"; v0.12.0 supports Kubernetes v1.36+ (Talos 1.14 default 1.37.1 qualifies); DRA API GA since Kubernetes 1.34 (<https://raw.githubusercontent.com/intel/intel-resource-drivers-for-kubernetes/gpu-v0.12.1/doc/gpu/README.md>). Whether it can share one iGPU between several pods: **unverified**. Rejected for now: beta, and sharing is not documented.
- **Proxmox:** today the whole device `0000:00:02.0` is bound to `vfio-pci` for VM 102 (brief). A whole-device passthrough can go to only one VM at a time, so the iGPU cannot serve docker-host and the Talos VM concurrently without SR-IOV. Proxmox hostpci options (`pcie=1`, `rombar`, q35/OVMF) are from the old handover and my knowledge: **unverified** this session.
- **SR-IOV VFs on UHD 770 (host kernel 7.0.14):** the community `strongtz/i915-sriov-dkms` 2026.11.26 states "Required kernel: 6.18.x ~ 7.3.x", requires Secure Boot disabled, and has a PVE host guide (<https://github.com/strongtz/i915-sriov-dkms>). So 7.0 is in its stated range, which implies it is **out-of-tree**. Whether Raptor Lake (i7-14700) is supported by it, and whether the mainline i915 or Xe has in-tree SR-IOV for it: **unverified** (my Kconfig fetch returned nothing). The guest would also need i915 in Talos (`drm/i915` extension exists).

## 11. Backup

- **VolSync v0.17.0** (2026-10-21): restic updated to v0.19.1, restic `--keep-within-*` retention added (<https://api.github.com/repos/backube/volsync/releases/latest>). `copyMethod` options include Direct, Clone, Snapshot (<https://raw.githubusercontent.com/backube/volsync/v0.17.0/docs/usage/restic/index.rst>). Clone/Snapshot need CSI volumes with snapshot support; local-path has none, so use Direct (not crash-consistent: stop the app or accept). NFS via `moverVolumes` (the handover's claim) is **unverified** here. VolSync controller idle memory: **unverified**.
- **CloudNativePG v1.30.2:** supports Kubernetes 1.34 to 1.36 and "tested, but not supported" on 1.37; Postgres 15 to 18 (<https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.30.2/docs/src/supported_releases.md>). Immich needs Postgres >=14 and <20 with VectorChord (`shared_preload_libraries = 'vchord.so'`) plus pgvector (<https://raw.githubusercontent.com/immich-app/immich/main/docs/docs/administration/postgres-standalone.md>). **Not worth it** for three small instances: an extra operator, and Kubernetes 1.37 is untested-unsupported. Use plain StatefulSets, `pg_dump`/`mariadb-dump` CronJobs to NFS, plus VolSync (or restic) for file volumes. Restore test per database is required before counting it as a backup.

## 12. Monitoring

Beszel v0.21.2 (2026-11-12) (<https://api.github.com/repos/henrygd/beszel/releases/latest>); its readme calls itself lightweight and "Docker stats" (<https://raw.githubusercontent.com/henrygd/beszel/main/readme.md>). I found no memory figures and no Kubernetes deployment statement in it (**unverified**). Beszel's Docker stats need a Docker/Podman socket, which Talos does not have (containerd): **unverified** but likely, so per-container stats may not work. VictoriaMetrics single-node is v1.157.0 (<https://api.github.com/repos/VictoriaMetrics/VictoriaMetrics/releases/latest>); the handover's 0.8 to 1.2 GB for the full stack is an unchecked claim. **Recommend:** keep Beszel hub only if host-level agent works in the dev cluster; otherwise defer monitoring (Talos provides `talosctl` stats) rather than add a Prometheus-class stack to a 4 GiB budget. No official idle figures to justify either.

## 13. Pod security

- Talos default: enforce `baseline`, audit and warn `restricted`, exempt namespace `kube-system` (<https://docs.siderolabs.com/kubernetes-guides/security/pod-security.md>). Keep it. LSIO images start as root and drop privileges; `restricted` requires non-root, so they can't be `restricted`; `baseline` permits root (from the Kubernetes standards, **unverified** this session). Per namespace: apps `baseline` (default, no label); Cilium in `kube-system` (exempt); namespaces with hostPath (local-path-provisioner, Intel GPU plugin) `privileged` label (hostPath is restricted at baseline: **unverified**); fixed-user apps can opt to `restricted` via namespace label.
- **Cilium default-deny:** an endpoint selected by any network policy transitions into default-deny for the selected direction; policies selecting all pods (`endpointSelector: {}`) in a namespace give a namespace default-deny (<https://raw.githubusercontent.com/cilium/cilium/v1.20.5/Documentation/security/policy/intro.rst>, `kubernetes.rst`). Explicit allows needed: DNS egress, `kube-apiserver` entity, `world` to the `ingress` identity, and `ingress` to each app (Gateway doc above). Exact manifests **unverified**.

## 14. Renovate

Renovate 45.12.1 (<https://api.github.com/repos/renovatebot/renovate/releases/latest>).

- `flux` manager: `HelmRelease`, `GitRepository`, `OCIRepository` and Flux system manifests (<https://docs.renovatebot.com/modules/manager/flux/>). Its default file patterns: **unverified**.
- `kubernetes` manager: **no default file patterns**; set `kubernetes.managerFilePatterns` (e.g. `kubernetes/**/*.yaml`) (<https://raw.githubusercontent.com/renovatebot/renovate/main/lib/modules/manager/kubernetes/readme.md>). It extracts container images; digests are pinned and updated by the `docker:pinDigests` preset (<https://docs.renovatebot.com/docker/>). `kustomize` manager handles image tags in `kustomization.yaml` and remote resources.
- `helmv3`: only `Chart.yaml`; not needed for Flux HelmReleases.
- Talos/Kubernetes versions: no manager in the module list (`argocd, cargo, crossplane, custom, flux, glasskube, helm-requirements, helm-values, helmfile, helmsman, helmv3, kubernetes`) and the custom-manager presets don't include Talos. Add a **custom regex manager** for `talosVersion`/`kubernetesVersion` in your config (datasource `github-releases` for `siderolabs/talos`, `docker` for `ghcr.io/siderolabs/kubelet`). Exact regex **unverified**.
- Pin comment: the old "Cilium 1.19.x" guard is no longer needed per section 3; instead use `packageRules` to hold Gateway API CRDs at the version Cilium supports.

## 15. Memory budget

Official sources do not publish idle memory for these components. Only the following are documented, and I will not invent the rest.

| Component | Documented figure | Source |
| --- | --- | --- |
| Talos OS + control plane | Minimum 2 GiB, recommended 4 GiB (VM total, includes etcd, apiserver, kubelet) | system-requirements |
| Flux controllers (operator `small`) | kustomize/helm limit 512Mi each (a limit, not idle) | fluxinstance.md |
| Cilium agent, operator, envoy | none found | unverified |
| Hubble | none found | unverified |
| ESO (3 pods), cert-manager (3 pods) | none found; chart `resources` empty | unverified |
| local-path-provisioner, Intel plugin, VolSync, Beszel | none found | unverified |
| Flux Operator | none found | unverified |

**Sizing implication:** apps are on top of the 4 GiB recommended floor. Measure real idle with `kubectl top` and `talosctl memory` on the dev cluster (W3), then size the VM; do not rely on this table. The brief's 3 GiB proof node is already **below** the documented 4 GiB recommendation (but above the 2 GiB minimum).

## Unverified

- Exact static-network machine config YAML for Talos 1.14 (LinkConfig/address schema not read).
- That the old schematic ID is still valid for 1.14.7; it must be recomputed with the i915, intel-ucode, qemu-guest-agent extensions (and `nfs-utils` only if needed).
- `talosctl gen config --with-secrets` flag and talhelper's secret handling.
- Whether NFSv4.2 client mounts on Talos need any extension.
- Whether Flux/helm-controller adopts a `helm install`ed Cilium release by name.
- Flux Kustomization docs on `dependsOn`, `healthChecks`, `wait`, `prune` (fetch failed).
- Memory of Flux Operator, Cilium (agent, operator, envoy), Hubble, ESO, cert-manager, local-path-provisioner, OpenEBS, VolSync, Beszel, Intel plugin.
- Whether the Cilium 1.20.4/1.20.5 Gateway failure (#50179) reproduces on this setup; the Gateway API version of Cilium 1.20.3.
- Whether Cilium 1.20.x is free of #46010-like failures on single-node Talos (not tested; only issue metadata read).
- Per-route or per-Gateway source-IP allow-list manifests (CiliumNetworkPolicy details) and mixed TCP/UDP LoadBalancer Services.
- Cilium default-deny policy manifests and the required allow set.
- 1Password plan type of the `xportal` account, and the API-call count per ExternalSecret refresh.
- ESO SDK provider docs at the exact v2.15.0 tag (page read was `latest` and flagged "not the latest version").
- VolSync `moverVolumes` NFS support and VolSync with local-path volumes.
- Proxmox hostpci settings for iGPU passthrough on PVE 9.2; in-tree SR-IOV support for UHD 770; whether `i915-sriov-dkms` supports the i7-14700; DRA iGPU sharing.
- Whether Beszel runs on Talos/Kubernetes and its Docker-socket dependency.
- PSA details: baseline allows root, forbids hostPath (from Kubernetes docs, not fetched).
- Renovate flux manager default file patterns and the Talos custom regex.
- Whether Flux 2.10.1 supports Kubernetes 1.37.
