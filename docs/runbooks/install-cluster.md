# Install the cluster

This builds the Talos VM, `talos-home`, and hands it to Flux. Use it for the first
build and for a rebuild. The design is in
[Kubernetes migration design](../kubernetes-migration.md).

## Before you begin

- Check that the Proxmox host has [enough free memory](../proxmox-host.md#memory):
  13 GiB for the VM and 2 GiB to spare. VMs 102 and 111 must be off.
- Apply the router role, which reserves `10.77.20.20` for the VM and lets MGMT reach
  TCP 6443 and 50000.
- Unlock 1Password, and check that you can sign in to Proxmox as `root` over SSH. Use
  `10.77.1.100` from MGMT, or the host's Tailscale address from anywhere else.
- Free local ports 6443, 18006, and 50000.

Everything goes through an SSH tunnel to Proxmox, so it works at home or away.

## Set up the shell

Run every step from the repository root, in the same Bash shell:

```sh
nix shell --inputs-from . .#kubernetes-tools .#opentofu nixpkgs#kubectl -c bash
```

```sh
umask 077
export PRIVATE="$(mktemp -d)"
export VAULT=5v7zjyz2kanfxgsui2jx735vum
export PVE=root@10.77.1.100
export TALOSCONFIG="$PRIVATE/talosconfig" KUBECONFIG="$PRIVATE/kubeconfig"
```

Get the `talosctl` that matches the cluster. This is the Apple silicon build:

```sh
curl -fsSL -o "$PRIVATE/talosctl" \
  https://github.com/siderolabs/talos/releases/download/v1.15.0/talosctl-darwin-arm64
echo "09128abdc02211ad46ff4061fddb35e677f899b01cb4d27eb88029a0a9fe88e6  $PRIVATE/talosctl" |
  shasum -a 256 -c && chmod 700 "$PRIVATE/talosctl"
talos() { "$PRIVATE/talosctl" -e 127.0.0.1 -n 127.0.0.1 "$@"; }
```

Open the tunnel:

```sh
ssh -fN -M -S "$PRIVATE/ssh" -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:18006:127.0.0.1:8006 \
  -L 127.0.0.1:50000:10.77.20.20:50000 \
  -L 127.0.0.1:6443:10.77.20.20:6443 "$PVE"
```

## Create the VM

Before a build or rebuild, verify the Proxmox Datacenter PCI resource mapping
`intel-uhd770` resolves to `0000:00:02.0` (`8086:a780`, IOMMU group 0) on
this host, with no other VM assigned the device. If the mapping is absent,
create it from the approved device in the Proxmox UI; do not edit its detected
subsystem ID. The provisioning token needs `Mapping.Use` for that mapping.
For the live handover, use the cutover runbook, not OpenTofu. After handover,
refresh the plan and stop if it proposes a VM replacement or an unexpected edit.

1. Check Proxmox's certificate. Stop if this doesn't print `200`:

   ```sh
   ssh "$PVE" cat /etc/pve/pve-root-ca.pem > "$PRIVATE/pve-ca.pem"
   curl -sS -o /dev/null -w '%{http_code}\n' --cacert "$PRIVATE/pve-ca.pem" https://127.0.0.1:18006/
   ```

1. Create the VM. The Proxmox provider ignores `SSL_CERT_FILE` on macOS, so its own
   certificate check is off. The tunnel and the previous step cover that:

   ```sh
   export TF_VAR_proxmox_endpoint=https://127.0.0.1:18006/ PROXMOX_VE_INSECURE=true
   export PROXMOX_VE_API_TOKEN="$(op read "op://$VAULT/proxmox_creds/username")=$(op read "op://$VAULT/proxmox_creds/password")"
   tofu -chdir=tofu/talos init -lockfile=readonly
   tofu -chdir=tofu/talos plan -out="$PRIVATE/plan"
   ```

   On a first build, the plan must add only the Talos ISO and VM 103, and change or
   destroy nothing.

   ```sh
   tofu -chdir=tofu/talos apply "$PRIVATE/plan"
   ```

OpenTofu keeps its state in `tofu/talos/terraform.tfstate`. Git ignores it, so keep it.

## Install Talos

The stock ISO is the bootstrap environment. The installer recorded in
[`talos/installer-image`](../../talos/installer-image) installs i915 from
[`talos/image-factory.yaml`](../../talos/image-factory.yaml). When changing
Talos versions, update the ISO, CLI and installer together. For a schematic
change, submit the checked-in schematic to Image Factory and record the
returned ID in the installer reference. The DRM rule in the machine patches
sets the Intel render device to group 44 and mode 0660 for allocated pods.

1. On the **first build**, create the cluster's secrets and save them. Don't use the
   vault that the cluster reads:

   ```sh
   "$PRIVATE/talosctl" gen secrets -o "$PRIVATE/secrets.yaml"
   op document create "$PRIVATE/secrets.yaml" --title talos-home-secrets --vault "$VAULT"
   ```

   On a **rebuild**, fetch them instead:

   ```sh
   op document get talos-home-secrets --vault "$VAULT" --out-file "$PRIVATE/secrets.yaml"
   ```

1. Generate the machine config:

   ```sh
   patches=()
   for patch in talos/*.patch.yaml; do
     patches+=(--config-patch-control-plane "@$patch")
   done
   "$PRIVATE/talosctl" gen config talos-home https://10.77.20.20:6443 \
     --install-image "$(<talos/installer-image)" \
     --with-secrets "$PRIVATE/secrets.yaml" --kubernetes-version "$(<kubernetes/version)" \
     --additional-sans 127.0.0.1 --output-types controlplane,talosconfig \
     --output "$PRIVATE" "${patches[@]}"
   "$PRIVATE/talosctl" validate -m metal --strict -c "$PRIVATE/controlplane.yaml"
   ```

1. Check the disks. The 100 GB system disk must be `sda`:

   ```sh
   talos get disks --insecure
   ```

1. Install Talos. The VM restarts from its disk:

   ```sh
   talos apply-config --insecure -f "$PRIVATE/controlplane.yaml"
   ```

1. Start etcd. It refuses until the install finishes, so this retries for a minute or
   two. If it reports `AlreadyExists`, etcd has already started, so press Ctrl+C:

   ```sh
   until talos bootstrap; do sleep 5; done
   ```

1. Get the Kubernetes login, point it at the tunnel, and wait for the API to print `ok`:

   ```sh
   talos kubeconfig "$KUBECONFIG" --force --merge=false
   kubectl config set-cluster talos-home --server=https://127.0.0.1:6443
   until kubectl get --raw /readyz; do sleep 5; done
   ```

## Install Cilium

The node isn't ready until it has a network. The first command waits for the node to
register, because Helm reports success too early without it. Flux takes over this Helm
release later:

```sh
kubectl wait --for=create node/talos-home --timeout=5m
kubectl apply --server-side --field-manager=kustomize-controller \
  -k kubernetes/infrastructure/controllers/gateway-api
release=kubernetes/infrastructure/controllers/cilium/release.yaml
yq 'select(.kind == "HelmRelease") | .spec.values' "$release" > "$PRIVATE/cilium.yaml"
helm upgrade --install cilium cilium --repo https://helm.cilium.io/ --namespace kube-system \
  --version "$(yq -N 'select(.kind == "HelmRelease") | .spec.chart.spec.version' "$release")" \
  -f "$PRIVATE/cilium.yaml" --wait --timeout 8m
kubectl wait --for=condition=Ready node/talos-home --timeout=120s
```

## Add the 1Password token

The cluster reads all its other secrets from 1Password with this token, so nothing in Git can
create it:

```sh
kubectl create namespace external-secrets
op read --no-newline "op://$VAULT/home-kubernetes read-only service account/credential" |
  kubectl -n external-secrets create secret generic onepassword-token --from-file=token=/dev/stdin
```

## Install Flux

Don't use `flux bootstrap`, because it pushes to `main`. Flux's files are already in
Git. The last command makes Flux follow `main`, so everything merged there is
installed:

```sh
kustomize build kubernetes/clusters/home/flux-system |
  yq 'select(.kind != "GitRepository" and .kind != "Kustomization")' |
  kubectl apply --server-side --field-manager=kustomize-controller -f -
kubectl wait --for=condition=Established crd -l app.kubernetes.io/part-of=flux --timeout=60s
kubectl -n flux-system wait --for=condition=Available deployment --all --timeout=300s
kubectl apply --server-side --field-manager=kustomize-controller \
  -k kubernetes/clusters/home/flux-system
```

## Check the result

The first command waits for the Flux step that creates all the others:

```sh
kubectl -n flux-system wait --for=condition=Ready kustomization/flux-system --timeout=5m
kubectl -n flux-system wait --for=condition=Ready kustomization --all --timeout=15m
kubectl get helmreleases -A
kubectl get pods -A
kubectl get node talos-home -o jsonpath='{.status.capacity.cpu}{"\n"}'
```

- Every Flux step and Helm release is ready, and every pod is ready or completed.
- Restart the node with `talos reboot`, wait two minutes, and check all of this again.
  It must now report 4 CPUs. It can report 1 until this first restart.
- From a device on the main Wi-Fi with Tailscale off, `nc -z -w 3 10.77.20.20 6443`
  and the same command for port 50000 fail.

Then close the tunnel and delete the private files. You can generate the Talos and
Kubernetes logins again from the saved secrets:

```sh
ssh -S "$PRIVATE/ssh" -O exit "$PVE"
rm -rf "$PRIVATE"
```

## Rebuild

> **Warning:** This deletes both of the VM's disks, including all app data on them.
> Check that every app's backup restores first.

Follow the same steps, with one change. Replace the `tofu plan` command with this
one, and check that the plan replaces only VM 103:

```sh
tofu -chdir=tofu/talos plan -replace=proxmox_virtual_environment_vm.talos -out="$PRIVATE/plan"
```

When every Flux step is ready, [restore the app data](restore-apps.md).

## Save and recover etcd

etcd holds the cluster's own records. Proxmox's [nightly backup](../proxmox-host.md#backups) copies
the system disk, which holds etcd, the machine config, and the cluster's keys. It leaves out the
app disk, because each app has its own backup.

If the system disk is lost and the app disk is intact, restore the newest good backup. Run this on
Proxmox. Pick an archive of several GB, because a tiny one holds no system disk:

```sh
pvesm list truenas-backups --vmid 103
archive=truenas-backups:backup/<file>
app_disk=$(qm config 103 | sed -n 's/^scsi1: //p')
echo "$app_disk"
qm stop 103
qmrestore "$archive" 103 --force --storage local-zfs
qm set 103 --scsi1 "$app_disk"
qm config 103
```

Don't go past `echo` unless it prints the app disk. The restore keeps that disk but detaches it, and
`qm set` attaches it again. Check that `scsi0` and `scsi1` are both listed, and then run
`qm start 103`. Flux brings the cluster up to date with Git.

Before you upgrade Talos or Kubernetes, save a copy of etcd too. It holds secrets, so keep it
private:

```sh
talos etcd snapshot etcd.snapshot
```

Use the copy only if etcd is lost and the app disk is intact. If the app disk is gone too, rebuild
instead, because the copy would point to volumes that no longer exist. Follow
[Talos's recovery steps][etcd-recovery], and start etcd from the copy:

```sh
talos bootstrap --recover-from=etcd.snapshot
```

[etcd-recovery]: https://docs.siderolabs.com/talos/v1.15/build-and-extend-talos/cluster-operations-and-maintenance/disaster-recovery
