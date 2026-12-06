# Talos node `talos-01` (VMID 200)

Single-node Talos v1.14.7 / Kubernetes v1.37.1 on Proxmox. Control plane and worker in one VM on the SRV VLAN, `10.77.20.20/24`.

## Files

| Path | Purpose |
| --- | --- |
| `schematic.yaml` | Image Factory schematic: `qemu-guest-agent`, `intel-ucode`, `i915` |
| `patches/*.yaml` | One concern per file, applied in name order by `generate.sh` |
| `generate.sh <secrets-bundle> <out-dir>` | `talosctl gen config` plus patches, then `talosctl validate --mode metal` |
| `.gitignore` | Keeps generated output and secrets out of Git |

Image (computed from `https://factory.talos.dev/schematics`):

- Schematic ID `8d9d492ba573cf55a2b3a2d10f99ae64f50636472d97a43a592e8532264dde52`
- ISO `https://factory.talos.dev/image/8d9d492ba573cf55a2b3a2d10f99ae64f50636472d97a43a592e8532264dde52/v1.14.7/metal-amd64.iso`
- Installer `factory.talos.dev/metal-installer/8d9d492ba573cf55a2b3a2d10f99ae64f50636472d97a43a592e8532264dde52:v1.14.7`

Use `nix shell nixpkgs#talosctl` (1.14.7). The flake pin is older.

## Decisions and sources

Docs base: `https://docs.siderolabs.com/talos/v1.14/`.

| Patch | Document | Source |
| --- | --- | --- |
| `10-install` | `UnattendedInstallConfig`: installer image, disk `/dev/sda`, `wipe: false` | `reference/configuration/runtime/unattendedinstallconfig`. Replaces `machine.install` (`reference/configuration/document-map`). Proxmox guide: virtual disk path may differ, check `talosctl get disks` |
| `20-hostname` | `HostnameConfig` static. The generated default has `auto: stable`, and the two conflict, so the patch deletes the default document and adds a new one | `reference/configuration/network/hostnameconfig`. Failure seen offline |
| `30-address-route` | `LinkAliasConfig` (`link.driver == "virtio_net"` becomes `lan0`) plus `LinkConfig` with address and default route. No MAC in the repo | `network/linkaliasconfig`, `network/linkconfig` (a route with no destination is a default route) |
| `31-resolvers` | `ResolverConfig` `10.77.1.1`. Also fed to CoreDNS | `network/resolverconfig` |
| `40-time` | `TimeSyncConfig` `bootTimeout: 3m` so a blocked NTP does not hold boot forever. Servers left at the default `time.cloudflare.com` (NTS). **If the SRV VLAN cannot reach it, set `ntp.servers` to `10.77.1.1`: unverified that the router serves NTP** | `network/timesyncconfig`, `configure-your-talos-cluster/system-configuration/time-sync` |
| `50-cni-none-no-kube-proxy` | Delete `KubeFlannelCNIConfig`, `KubeProxyConfig enabled: false` | `https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium.md` |
| `60-untaint` | Delete the control-plane taint and the `exclude-from-external-load-balancers` label | `deploy-and-manage-workloads/workloads-on-controlplane` |
| `70-user-volume` | `UserVolumeConfig` `local-path-provisioner`, any non-system disk, `minSize: 32GiB`. Mounts at `/var/mnt/local-path-provisioner` | `configure-your-talos-cluster/storage-and-disk-management/disk-management/user`, `https://docs.siderolabs.com/kubernetes-guides/csi/local-storage.md` |
| `80-sysctl` | `SysctlConfig` `vm.overcommit_memory: "1"` | `reference/configuration/runtime/sysctlconfig` |
| `90-api-sans` | Talos API SANs (`machine.certSANs`) and Kubernetes API SANs (`KubeAPIServerConfig.certExtraSANs`): `127.0.0.1`, `localhost`, `10.77.20.20`, `talos-01`. Works for direct and tunnelled use | `reference/configuration/v1alpha1/config`, `kubernetes/kubeapiserverconfig` |

Left at Talos defaults on purpose: pod CIDR `10.244.0.0/16`, service CIDR `10.96.0.0/12` (the generated `KubeNetworkConfig` shows them), KubePrism on 7445 (generated `KubePrismConfig`), Pod Security (baseline enforce).

### Sizes

- Memory, cores: parameters. Talos minimum for a control plane is 2 GiB and 2 cores, recommended 4 GiB and 4 cores (`getting-started/system-requirements`). First boot at 4 GiB is allowed.
- System disk 20 GiB: minimum is 10 GiB, and EPHEMERAL holds images. Thin on ZFS, so unused space costs nothing.
- Data disk 48 GiB: Docker volumes total 23 GiB today, so about 2x for headroom. `minSize: 32GiB` fails visibly if the disk is smaller. A zvol can be grown later; the user volume does not grow by itself (no `grow`/`maxSize` set): unverified how to expand it in place.

### Extensions

- `qemu-guest-agent`: required for `--agent enabled=1` (Proxmox guide warns not to enable the agent without it).
- `intel-ucode`, `i915`: included now. Cost: a larger image and a few modules; with no GPU present `i915` has nothing to bind. **Unverified** that nothing logs errors without a GPU; check `talosctl dmesg | grep -i i915` on first boot.
- NFS: **no extension or config needed for NFSv4.2.** The Talos kernel config has `CONFIG_NFS_V4=y` and `CONFIG_NFS_V4_2=y` (`https://raw.githubusercontent.com/siderolabs/pkgs/main/kernel/build/config-amd64`, read today, `main` branch, not the 1.14 tag). The `nfs-utils` extension only adds `rpcbind` and `rpc.statd` for NFSv3 locking (`https://raw.githubusercontent.com/siderolabs/extensions/main/storage/nfs-utils/README.md`). A real mount is the proof, see "Proven only on the VM". TrueNAS must allow `10.77.20.20` on the exports (brief).

## Runbook

All Proxmox commands run as root on the Proxmox host (`ssh root@proxmox`). Laptop commands run in this directory with talosctl 1.14.7.

### 0. Secrets bundle (once)

```bash
nix shell nixpkgs#talosctl --command talosctl gen secrets -o "$SCRATCH/home.secrets.yaml"
```

Store it as a document in 1Password vault `kubernetes`, then keep only that copy. Never commit it. `generate.sh` does not create it and does not call `op`.

### 1. Generate the machine config

```bash
export OUT=$HOME/.local/state/talos-home      # outside the repo
nix shell nixpkgs#talosctl --command ./generate.sh "$SCRATCH/home.secrets.yaml" "$OUT"
export TALOSCONFIG=$OUT/talosconfig
```

`generate.sh` refuses a tracked output path or secrets file and prints no secrets. The output holds keys: keep it mode 700, never commit it. Do not write to `~/.talos/config`.

### 2. Download the ISO onto the host

Check free space and the ISO path first: `pvesm status` and `pvesm path local:iso/x` should show the directory. Undo: delete the file.

```bash
ID=8d9d492ba573cf55a2b3a2d10f99ae64f50636472d97a43a592e8532264dde52
wget -O /var/lib/vz/template/iso/talos-v1.14.7-metal-amd64.iso \
  "https://factory.talos.dev/image/$ID/v1.14.7/metal-amd64.iso"
sha256sum /var/lib/vz/template/iso/talos-v1.14.7-metal-amd64.iso
```

Expected size: 448081920 bytes (HTTP HEAD, 2026-12-03). **Unverified:** Image Factory publishes no checksum that I found. Download the same URL on the laptop with `curl -L` and confirm the `shasum -a 256` matches, or accept the HTTPS transport.

### 3. Create VM 200

Check it is free: `qm status 200` must say "does not exist". Do not touch 120. Set `CORES` and `MEM` (MiB; 4096 minimum recommended).

```bash
CORES=4; MEM=4096
qm create 200 --name talos-01 --ostype l26 \
  --bios ovmf --machine q35 \
  --efidisk0 local-zfs:1,efitype=4m,pre-enrolled-keys=0 \
  --cpu host --cores "$CORES" \
  --memory "$MEM" --balloon 0 \
  --scsihw virtio-scsi-pci \
  --scsi0 local-zfs:20,discard=on,ssd=1,cache=writethrough \
  --scsi1 local-zfs:48,discard=on,ssd=1,cache=writethrough \
  --net0 virtio,bridge=vmbr0,tag=20 \
  --ide2 local:iso/talos-v1.14.7-metal-amd64.iso,media=cdrom \
  --boot 'order=scsi0;ide2' \
  --agent enabled=1 --serial0 socket \
  --onboot 0
```

Option sources: `https://pve.proxmox.com/pve-docs/qm.1.html` (all option names and `pre-enrolled-keys`, `efitype`, `--balloon 0`, `--onboot` default 0, `--serial0 socket`, `agent enabled=`) and the Talos Proxmox guide `platform-specific-installations/virtualized-platforms/proxmox` (`ovmf`, `q35`, CPU `host`, `virtio-scsi-pci` not `virtio-scsi-single`, ballooning off, `virtio` NIC, EFI disk 4 MB, pre-enroll keys off, write-through cache, discard and SSD emulation, agent only with the extension). Bridge and tag follow the existing VMs (brief). `scsi0` is the system disk (`/dev/sda`), `scsi1` the data disk. The boot order trying the empty disk first, then the ISO, is my choice: **unverified** that OVMF falls through; if it does not, use `order=ide2;scsi0` and remove the ISO after step 5.

Undo: `qm stop 200; qm destroy 200 --purge --destroy-unreferenced-disks 1` and delete the ISO file.

**Backups.** The nightly job `backup-truenas-daily` runs at 02:30 with `all 1` and `exclude 9001,9003,120` (`/etc/pve/jobs.cfg`, read 2026-12-03), so it will back up VM 200 unless 200 is added to that list. Before the first night, decide: add VM 200 to the exclude list (Datacenter, Backup, edit the job), or accept it. The data disk would be backed up with it (`backup=1` is the default).

### 4. First boot

```bash
qm start 200
qm terminal 200        # serial console, exit with Ctrl+O
```

The node boots into maintenance mode with no static config yet, so it takes a DHCP lease from the pool (`.50`-`.250`). Read the address from the console. Call it `$DHCP_IP`. (Alternatively set `ip=` on the kernel line, Proxmox guide "Without DHCP".) Confirm the disks:

```bash
talosctl get disks --insecure --nodes "$DHCP_IP"
```

Expect `sda` (about 20 GiB) and `sdb` (about 48 GiB). If the system disk is not `/dev/sda`, edit `patches/10-install.yaml` and regenerate. From the laptop this needs a route to the SRV VLAN. For this step and step 5, open the step 6 tunnel with `$DHCP_IP` in place of `10.77.20.20` and use `--nodes 127.0.0.1`; close it once the node has rebooted onto its static address.

### 5. Apply the config

```bash
talosctl apply-config --insecure --nodes "$DHCP_IP" --file "$OUT/controlplane.yaml"
```

Talos installs, reboots and comes up at `10.77.20.20`. Remove the ISO afterwards: `qm set 200 --ide2 none,media=cdrom`.

### 6. Reach the node

Direct from the SRV VLAN, or by tunnel through a host on it:

```bash
ssh -N -L 50000:10.77.20.20:50000 -L 6443:10.77.20.20:6443 <srv-host>
```

Tunnelled: `talosctl config endpoint 127.0.0.1` and `talosctl config node 10.77.20.20` (the endpoint is the tunnel, the node stays the target, as in step 7); kubectl uses `https://127.0.0.1:6443`. The certificates carry `127.0.0.1`, so both work. Direct: endpoint and node `10.77.20.20`.

### 7. Bootstrap

```bash
talosctl config endpoint 127.0.0.1
talosctl config node 10.77.20.20      # with a tunnel the node must still be the real address
talosctl bootstrap
talosctl kubeconfig "$OUT/kubeconfig" --merge=false
export KUBECONFIG=$OUT/kubeconfig
```

Run `bootstrap` once only. The kubeconfig server is `https://10.77.20.20:6443`; when tunnelling, set it to `127.0.0.1` with `kubectl config set-cluster home --server=https://127.0.0.1:6443`. **Unverified:** `--node` with an endpoint of `127.0.0.1` through a tunnel; if it fails, use `--nodes 127.0.0.1`.

### 8. Cilium: within about 10 minutes

After bootstrap Talos waits at "node not ready" because there is no CNI. The Talos docs give about 10 minutes before the node retries (`https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium.md`). Install Cilium now, as `install_cilium` in `scripts/dev-cluster.sh` does on dev (the Gateway API CRDs first, then the Helm release that Flux later adopts), with `k8sServiceHost: localhost`, `k8sServicePort: 7445`. If the window passes, the retry is harmless: install anyway.

Flux comes after that and nothing here installs it: create the bootstrap Secret (`kubernetes/README.md`, "Prod bootstrap secret"), install the Flux Operator as `install_flux` in `scripts/dev-cluster.sh` does, then `kubectl apply -k kubernetes/bootstrap/prod`. **Not run on prod.** That last step brings up the platform only: prod's `apps` Kustomization reads `kubernetes/clusters/prod/apps/kustomization.yaml`, which lists no app until one is enabled there (`kubernetes/README.md`, "Dev versus prod"). Before enabling the first app, check that `infra-crds`, `infra-controllers`, `infra-configs` and `apps` are Ready, that `apps` has no child Kustomizations, and that `ClusterSecretStore/secrets`, the issuer, the wildcard certificate and the Gateway addresses are in order. Then enable one app at a time: restore, the isolated `verify`, and only then its cutover steps (`docs/kubernetes-migration.md`). Unproven: all of it, including an empty app list becoming Ready (read from the kustomize-controller source, not run).

### 9. Health checks

```bash
talosctl health --nodes 10.77.20.20
talosctl get members
talosctl get volumestatus u-local-path-provisioner     # phase ready, /var/mnt/local-path-provisioner
talosctl read /proc/sys/vm/overcommit_memory           # 1
talosctl get timestatus                                # SYNCED true
kubectl get nodes -o wide                              # talos-01 Ready, no taints
kubectl get node talos-01 -o jsonpath='{.spec.taints}' # empty
kubectl get pods -A                                    # none Pending
```

Expected output is from the docs; I have not run these against a real node.

### 10. Reset if bootstrap fails

```bash
talosctl reset --nodes 10.77.20.20 --graceful=false --reboot
```

This wipes STATE and EPHEMERAL and reboots into maintenance mode (the Talos docs: `talosctl reset`). Whether the user volume is wiped by default: **unverified**, use `--system-labels-to-wipe` deliberately, or destroy the VM (undo in step 3) and recreate. Regenerate nothing: the same bundle gives the same CA. To start over with a new cluster identity, create a new bundle.

### 11. Upgrading Talos

```bash
talosctl upgrade --nodes 10.77.20.20 \
  --image factory.talos.dev/metal-installer/8d9d492ba573cf55a2b3a2d10f99ae64f50636472d97a43a592e8532264dde52:v<new>
```

Change the version in `patches/10-install.yaml` too, so regenerated configs match. A new extension means a new schematic ID: `curl -X POST --data-binary @schematic.yaml https://factory.talos.dev/schematics`. Take an etcd snapshot first: `talosctl etcd snapshot db.snap`. Kubernetes upgrades are separate (`talosctl upgrade-k8s`, not run).

## Direct access: router rules needed (not applied)

From MGMT (laptop) to `10.77.20.20`:

1. TCP 50000 (Talos API).
2. TCP 6443 (Kubernetes API).

For service access later: TCP 80/443 to the Gateway address (`.30`-`.39` range). The existing docker-host 443 rule is unaffected. Until then use the SSH tunnel.

## At cutover: iGPU (not part of this runbook)

Needed: remove the iGPU `hostpci` from VM 102, add `hostpci0: 0000:00:02.0` to VM 200 (q35/OVMF; `pcie=1` may be needed), stop docker-host first, and run the Intel GPU device plugin in Kubernetes. Sources: Proxmox `qm` docs for `--hostpci[n]`; the Talos `i915` extension. **Unverified** on this hardware: guest driver binding, `/dev/dri` presence, whether whole-device passthrough works on UHD 770 in this VM, and ROM/reset quirks.

## Not covered yet

- Firewall or `NetworkRuleConfig` hardening, and restricting the API to the SRV VLAN.
- Secure Boot and disk encryption (user volume and STATE).
- etcd snapshot schedule, backups of the data disk.
- Cilium, Flux, External Secrets: see `kubernetes/`.
- NTP reachability decision (see `40-time`).
- Memory sizing with the real workload; start-on-boot (`onboot` is 0 until the cluster is proven).
- Kubernetes upgrade procedure and Renovate rules for the Talos pins.
- Resizing the data disk.
