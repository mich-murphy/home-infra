<h1>
<picture>
  <source media="(max-width: 1150px)" srcset="docs/images/header-narrow.svg">
  <img src="docs/images/header.svg" alt="Home infrastructure">
</picture>
</h1>

This repository defines a single-server Proxmox homelab as code: its virtual machines, network, and self-hosted apps. It's my own setup, so use it as a reference rather than a template.

**Start here:** [Build the lab](#build-the-lab) · [Install Talos and Flux](#install-the-cluster) · [Check access](#gateways-and-network-policy) · [Respond to alerts](#home-monitoring-alerts) · [Restore data](#restore-app-data) · [Recovery kit](#recovery-kit)

For pull requests, local checks and host configuration, see [Contributing](CONTRIBUTING.md).

## How it works

One Talos VM runs the control plane and workloads. A merge to `main` rolls
out through [Flux](kubernetes/clusters/home/). Git doesn't configure the
physical host, TrueNAS datasets, tailnet grants or every in-app setting.
Keep independent backups. A single node cannot provide failover.

| Path | Owns |
| --- | --- |
| [network](network/inventory.yaml) | Shared VLANs, subnets and addresses |
| [tofu/proxmox](tofu/proxmox/) | Proxmox guests other than Talos |
| [tofu/network](tofu/network/) | UniFi networking |
| [ansible](ansible/) | UniFi OS Server and the MikroTik router |
| [tofu/talos](tofu/talos/) and [talos](talos/) | VM 103, Image Factory schematic and public machine patches |
| [clusters/home](kubernetes/clusters/home/) | Flux controllers, Git source, reconciliation order and [app inventory](kubernetes/clusters/home/apps/apps.yaml) |
| [infrastructure](kubernetes/infrastructure/) | Cluster controllers and their configuration |
| [apps](kubernetes/apps/) and [components](kubernetes/components/) | Workloads, storage, routes, policy and shared backup settings |
| [monitoring](kubernetes/monitoring/) | Prometheus, Grafana, Loki, Alloy and alerts |

Cilium serves HTTPS on separate home, media and admin addresses. RouterOS
controls direct access; a Tailscale subnet router advertises selected addresses
without requiring a proxy per app. A separate shared device serves Plex and
Seerr only. cert-manager obtains the wildcard certificate. External Secrets
reads a dedicated 1Password vault.

OpenEBS provisions local LVM volumes. VolSync snapshots app claims for
off-site backup; shared files live on TrueNAS over NFS. The Proxmox backup
includes the Talos system disk, **not** the app disk.

## Build the lab

1. Install [Nix](https://nixos.org/) with flakes enabled. Run `nix develop` at the repository root.
1. Check the [Proxmox host](CONTRIBUTING.md#proxmox-host), [cabling](CONTRIBUTING.md#proxmox-host-cabling)
   and [Ubuntu template](CONTRIBUTING.md#proxmox-cloud-templates).
1. [Provision the VMs and UniFi network](CONTRIBUTING.md#run-opentofu).
   For an existing lab, recover state and the controller backup first. If the
   state predates the OpenTofu cutover, follow the [migration runbook](CONTRIBUTING.md#migrate-existing-terraform-state).
   Keep VM 111 stopped outside changes. Don't start it during nightly backups.
1. [Prepare the router](CONTRIBUTING.md#prepare-the-router), verify out-of-band access,
   then [apply the strict configuration](CONTRIBUTING.md#apply-the-strict-configuration).
   If locked out, [recover via ether7](CONTRIBUTING.md#recover-the-router).
1. Install or restore TrueNAS and [export its shares](CONTRIBUTING.md#shares).
1. [Install the cluster](#install-the-cluster), [restore app data](#restore-app-data)
   and [check client access](#check-who-can-reach-what).

### Networks and VLANs

`network/inventory.yaml` defines the VLAN IDs, subnets, and addresses.
OpenTofu and Ansible both read it.

The following table lists the networks:

| Network | Purpose |
| --- | --- |
| MGMT | Wired management |
| SRV | TrueNAS and the Kubernetes node |
| DFLT | Main wireless clients |
| KDS | Wireless clients with filtered DNS |
| GST | Guest wireless clients, isolated |
| DMZ | Reserved, isolated physical network |
| OOB | Break-glass router access on `ether7` |

## Install the cluster

This builds the Talos VM, `talos-home`, and hands it to Flux. Use it for the first
build and for a rebuild. If you are replacing VM 103, read [Rebuild](#rebuild) **before** planning any change.

### Cluster prerequisites

- Check that the Proxmox host has [enough free memory](CONTRIBUTING.md#memory):
  13 GiB for the VM and 2 GiB to spare. VM 111 must be off.
- Apply the router role, which reserves `10.77.20.20` for the VM and lets MGMT reach
  TCP 6443 and 50000.
- Unlock 1Password, and check that you can sign in to Proxmox as `root` over SSH. Use
  `10.77.1.100` from MGMT, or the host's Tailscale address from anywhere else.
- Free local ports 6443, 18006, and 50000.

Everything goes through an SSH tunnel to Proxmox, so it works at home or away.

### Set up the shell

Start with a clean checkout of the reviewed `main` revision. The first Cilium
install uses local values, but Flux follows the remote branch. Stop on any
error or unexpected revision. Use the same Bash shell from the repository root:

```sh
git fetch origin main
git status --short
git rev-parse HEAD origin/main
nix shell --inputs-from . .#kubernetes-tools .#opentofu nixpkgs#kubectl -c bash
```

```sh
set -o pipefail
umask 077
export PRIVATE="$(mktemp -d)"
export VAULT=5v7zjyz2kanfxgsui2jx735vum
export PVE=root@10.77.1.100
export TALOSCONFIG="$PRIVATE/talosconfig" KUBECONFIG="$PRIVATE/kubeconfig"
talos() { talosctl -e 127.0.0.1 -n 127.0.0.1 "$@"; }
```

Open the tunnel:

```sh
ssh -fN -M -S "$PRIVATE/ssh" -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:18006:127.0.0.1:8006 \
  -L 127.0.0.1:50000:10.77.20.20:50000 \
  -L 127.0.0.1:6443:10.77.20.20:6443 "$PVE"
```

### Create the VM

Before a build or rebuild, verify the Proxmox Datacenter PCI resource mapping
`intel-uhd770` resolves to `0000:00:02.0` (`8086:a780`, IOMMU group 0) on
this host, with no other VM assigned the device. If the mapping is absent,
create it from the approved device in the Proxmox UI; do not edit its detected
subsystem ID. The provisioning token needs `Mapping.Use` for that mapping.
For changes to an existing cluster, stop if the plan proposes an unplanned VM
replacement or any unexpected edit.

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

OpenTofu keeps its state in `tofu/talos/terraform.tfstate`. Keep an encrypted
copy outside the checkout after each apply. If state is lost and the VM or
ISO exists, restore state or import the existing resources before planning.

### Install Talos

The stock ISO is the bootstrap environment. The installer recorded in
[`talos/installer-image`](talos/installer-image) installs i915 from
[`talos/image-factory.yaml`](talos/image-factory.yaml). When changing
Talos versions, update the ISO, CLI and installer together. For a schematic
change, submit the checked-in schematic to Image Factory and record the
returned ID in the installer reference. The DRM rule in the machine patches
sets the Intel render device to group 44 and mode 0660 for allocated pods.

Git holds the [patches](talos/) and version pins, never the generated
machine config, logins, secret bundle or snapshots. See the
[Talos reproducibility guide](https://docs.siderolabs.com/talos/v1.15/configure-your-talos-cluster/system-configuration/reproducible-machine-configuration).

1. On the **first build**, create the cluster's secrets and save them. Don't use the
   vault that the cluster reads:

   ```sh
   talosctl gen secrets -o "$PRIVATE/secrets.yaml"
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
   talosctl gen config talos-home https://10.77.20.20:6443 \
     --install-image "$(<talos/installer-image)" \
     --with-secrets "$PRIVATE/secrets.yaml" --kubernetes-version "$(<kubernetes/version)" \
     --additional-sans 127.0.0.1 --output-types controlplane,talosconfig \
     --output "$PRIVATE" "${patches[@]}"
   talosctl validate -m metal --strict -c "$PRIVATE/controlplane.yaml"
   ```

1. Check the disks. The system disk must be `sda` and the separate app disk must have serial `talos-app-lvm`. Both are 100 GiB; size alone cannot identify them:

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

### Install Cilium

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

### Add the 1Password token

The cluster reads all its other secrets from 1Password with this token, so nothing in Git can
create it:

```sh
kubectl create namespace external-secrets
op read --no-newline "op://$VAULT/home-kubernetes read-only service account/credential" |
  kubectl -n external-secrets create secret generic onepassword-token --from-file=token=/dev/stdin
```

### Install Flux

Keep user traffic blocked during a rebuild, including the shared Tailscale
device. Empty volumes can expose first-run setup before data is restored.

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

### Check the result

The first command waits for the Flux step that creates all the others:

```sh
kubectl -n flux-system wait --for=condition=Ready kustomization/flux-system --timeout=5m
kubectl -n flux-system get kustomization flux-system -o jsonpath='{.status.lastAppliedRevision}{"\n"}'
kubectl -n flux-system get kustomizations
kubectl get pvc -A
talos get extensions
kubectl get node talos-home -o json | jq '.status.allocatable["gpu.intel.com/i915"]'
```

Compare the revision with `git rev-parse HEAD`. Check for the i915 extension,
two allocatable GPU shares, and a bound `openebs/thin-pool-size` claim.

**On a rebuild, [restore app data](#restore-app-data) now.** Wait for the
storage and network prerequisites, the target claims, backup credentials
and ReplicationSources, not for every app. Nextcloud refuses to start on
empty volumes. A first install without a compatible backup needs separate
Nextcloud provisioning; don't disable its restore checks to get a green status.

After recovery, verify the whole cluster:

```sh
kubectl -n flux-system wait --for=condition=Ready kustomization --all --timeout=15m
kubectl get helmreleases -A
kubectl get httproutes -A -o json | jq -e '
  .items | length > 0 and all(.[];
    . as $route | all(.spec.parentRefs[]; . as $ref |
      any($route.status.parents[]?;
        .controllerName == "io.cilium/gateway-controller" and
        .parentRef.name == $ref.name and .parentRef.sectionName == $ref.sectionName and
        (.parentRef.namespace // $route.metadata.namespace) == ($ref.namespace // $route.metadata.namespace) and
        (.conditions | map(select(.observedGeneration == $route.metadata.generation and .status == "True").type)
          | contains(["Accepted", "ResolvedRefs"])))))'
kubectl get pods -A
kubectl get node talos-home -o jsonpath='{.status.capacity.cpu}{"\n"}'
```

- Every Flux step and Helm release is ready, the route check prints `true`,
  and every pod is ready or completed.
  Check the [actual paths](#check-who-can-reach-what)
  before reopening access. Confirm Nextcloud's observed proxy IP still
  matches `TRUSTED_PROXIES` in its release; don't trust the whole pod network.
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

### Rebuild

> **Warning:** This deletes both of the VM's disks, including all app data on them.
> Check that every app's backup restores first.

Follow the installation steps. In a clean checkout, [recover the OpenTofu
state](#back-up-and-recover-state) before planning. Check that
`tofu -chdir=tofu/talos state list` includes `proxmox_virtual_environment_vm.talos`.
Replace the `tofu plan` command with this one and check that the plan replaces
only VM 103:

```sh
tofu -chdir=tofu/talos plan -replace=proxmox_virtual_environment_vm.talos -out="$PRIVATE/plan"
```

Restore volumes at [Check the result](#check-the-result), before waiting for all apps.

### Save and recover etcd

etcd holds the cluster's own records. Proxmox's [nightly backup](CONTRIBUTING.md#backups) copies
the system disk, which holds etcd, the machine config, and the cluster's keys. It leaves out the
app disk, because each app has its own backup.

If the system disk is lost and the app disk is intact, restore the newest good backup. Run this on
Proxmox. First inspect the selected backup's disk inventory and backup log. Stop unless
the archive includes `scsi0` and **excludes** `scsi1`. Neither archive size nor
the current VM config proves this. A forced restore can delete disks it
replaces. If in doubt, restore to an isolated VM, not over VM 103.

```sh
pvesm list truenas-backups --vmid 103
read -r -p 'Verified archive volume ID: ' archive
app_disk=$(qm config 103 | sed -n 's/^scsi1: //p')
echo "$app_disk"
```

Confirm the attachment contains the expected volume and serial `talos-app-lvm`.
Save it outside the VM. Only after those checks:

```sh
qm stop 103
qmrestore "$archive" 103 --force --storage local-zfs
qm set 103 --scsi1 "$app_disk"
qm config 103
```

The excluded disk may be detached. `qm set` reattaches it. Check that `scsi0` and `scsi1` are both listed, and then run
`qm start 103`. Flux brings the cluster up to date with Git.

Before you upgrade Talos or Kubernetes, save a copy of etcd too. It holds secrets, so keep it
private. Set `SNAPSHOT` to a new absolute path on protected storage outside
this checkout and the temporary directory. Use the tunnel and Talos login
from the install shell, with `umask 077`:

```sh
talos etcd snapshot "${SNAPSHOT:?set a private snapshot path}"
```

Use the copy only if etcd is lost and the app disk is intact. If the app disk is gone too, rebuild
instead, because the copy would point to volumes that no longer exist. Follow
[Talos's recovery steps][etcd-recovery], and use snapshot bootstrap **instead of** ordinary bootstrap.
Confirm `talos get etcdmembershipstatus` shows `joining` before proceeding:

```sh
talos bootstrap --recover-from="${SNAPSHOT:?set the saved snapshot path}"
```

[etcd-recovery]: https://docs.siderolabs.com/talos/v1.15/build-and-extend-talos/cluster-operations-and-maintenance/disaster-recovery

## Gateways and network policy

| Gateway | Router DNS | Tailscale and public DNS | Who connects directly |
| --- | --- | --- | --- |
| `home` | 10.77.80.11 | 10.77.80.11 | Nobody: Tailscale only |
| `media` | 10.77.80.20 | 10.77.80.21 | DFLT, KDS and MGMT to .20, KDS also to .21 |
| `admin` | 10.77.80.30 | 10.77.80.30 | MGMT |

RouterOS blocks direct LAN access to `home`. Its Service source ranges alone
would allow MGMT and DFLT. Talos doesn't see which gateway address a
request used. Inside the cluster, Cilium enforces pod policy independently.
The gateway listener selects namespaces by class, not individual users.

### Turn the gateways on

1. Export the router's configuration, and keep the OOB port free for recovery.
1. Confirm the three Gateways are `Programmed`, the certificate is `Ready`,
   and no gateway Service has a node port.
1. Apply the router role with `routeros_enable_cluster_gateways` enabled to
   install the routes, DNS records and firewall rules.
1. Apply `talos/firewall.patch.yaml`, and then run the checks below.

### Check who can reach what

Run these again after the router or the node restarts, and after a Cilium upgrade. No app
needs to be running: a gateway answers an unknown name with a valid certificate and 404.

1. From each network, set `address` to each of the four addresses in turn:

   ```sh
   /usr/bin/curl -sS -o /dev/null -w '%{http_code}\n' --connect-timeout 5 \
     --resolve "check.local.elmurphy.com:443:$address" https://check.local.elmurphy.com/
   ```

   Only the addresses in the last column of the table may answer. SRV, guest Wi-Fi, and
   the internet must get no answer from any of them.
1. Ask `home` and `media` for `grafana.local.elmurphy.com`. Expect 404.
1. Apply a route from an `admin` namespace that names the `media` gateway. Expect
   `NotAllowedByListeners`, and then delete it.
1. From an ordinary pod, try TrueNAS and both cluster APIs. Expect no answer.
1. From the same pod, ask each gateway for one of its apps over HTTPS. Expect 403.

#### qBittorrent peers

The qBittorrent web route is separate from the peer listener. The
`Local` load balancer can still have a health-check NodePort; this is
not an application port. With the gateways on, `routeros_qbittorrent_peer_protocols`
selects which WAN transports to forward on port 25565 to `10.77.80.40`.
Set it to `[]` and reconcile the firewall to close incoming peers without
disabling the web gateways. The current inventory enables TCP and UDP.
After a router or node change, verify the configured transports from outside
the LAN and confirm that the web UI port is not reachable through the peer address.

### Away from home

The `tailnet-router` pod advertises 10.77.80.11, 10.77.80.21, 10.77.80.30, and the
node, 10.77.20.20, to the tailnet. The policy in `mich-murphy/tailscale-acl` decides which devices can use them.
The pod keeps its identity on a volume, so it joins once. If that volume is lost:

1. Get the login link in a private terminal. Alloy excludes the `tailscale`
   containers in both `tailnet-router` and `friends-media`; use `kubectl logs`,
   not Loki. See [the log exception](#tailscale-logs). Don't
   restart the router pod or node just to retrieve the existing link.

   ```sh
   kubectl -n tailnet-router logs deploy/tailnet-router -c tailscale | grep -F login.tailscale.com
   ```

1. Open it as the tailnet admin and approve the device. It joins as `tag:gateways`, and
   its routes are approved automatically.

The pod may reach only the gateways, apps in namespaces with an access class, the
Kubernetes API, TrueNAS's web page, DNS, and the internet. It may also use UDP 41641 to
MGMT, DFLT, and KDS, so devices at home connect to it directly and not through a slow relay. The workload policy starts with no allowed ingress. Each app's policy
must grant its actual clients access, including Cilium's ingress identity.

#### Use kubectl over Tailscale

Under the intended tailnet policy, only `laptop` and `macbook` can reach the Kubernetes API this way, on TCP 6443. They still
need a Kubernetes login. Point it at the node:

```sh
kubectl config set-cluster talos-home --server=https://10.77.20.20:6443
```

While Tailscale is on, these devices reach the node only through Tailscale, even at home.
For `talosctl`, or if the router pod is down, use the
[SSH tunnel through Proxmox](#set-up-the-shell).

### Add an app

- Label its namespace and routes with `access.elmurphy.com/class`. CI rejects a route
  whose class, namespace, and gateway don't match, but it can't tell that an admin app was
  given the wrong class.
- Copy Grafana's route and its ingress rule from `kubernetes/monitoring/configs/route.yaml`.
  All gateways share one redirect from HTTP to HTTPS, so don't add one for the app.
  In the rule for the `ingress` identity, allow only the port the app's pod listens on.
- Pods can use only DNS until a policy allows more. For internet access, copy the ranges in
  `kubernetes/apps/miniflux/network-policy.yaml`, which leave out home networks.
- Use the `app-data` storage class. It keeps the volume if its claim is deleted.

### Pods that need a gateway

Except for `tailnet-router`, pods can't use any gateway. Over plain HTTP they still get the redirect, which carries no
app content. An app that must call another app through a gateway, such as for single
sign-on, needs an exception to `no-pods-through-gateways`. Limit it to the calling app, and
allow only the other app in its egress policy, because Cilium decides by the pods behind the
gateway and not by its address.

### TrueNAS web page

`kubernetes/apps/truenas-route` sends `truenas.local.elmurphy.com` on the `admin`
gateway to TrueNAS. The gateway trusts only the certificate copied into `backend.yaml`.
When TrueNAS's certificate is renewed, replaced or expires, the address returns 503, and
no alert covers it. After a renewal, run this on TrueNAS and put the output in the
`truenas-backend-ca` ConfigMap:

```bash
midclt call system.general.config | jq -r .ui_certificate.certificate
```

Print only that field, because the full reply can include the private key. If the new
certificate's name isn't `localhost`, change `hostname` in the `BackendTLSPolicy` too.

### Share Plex and Seerr with friends

Friends don't use the gateways. The `friends-media` pod is a separate Tailscale
device that serves only Plex, on port 443, and Seerr, on port 8443. It joins as
`tag:friends-media`, so it inherits nobody's access. The policy in
`mich-murphy/tailscale-acl` lets `group:plex` and the admin reach those ports, and
gives the tag no outbound access. The pod may send UDP to any public address, and UDP
41641 to MGMT, DFLT, and KDS, so players connect directly and not through a slow relay.

Plex apps find the server through the addresses it publishes to plex.tv. They're in
the `custom-connections` field of the 1Password item `plex`, separated by a comma:
the home address, and then `https://<device-name>:443`. If the device's name changes,
update that field, refresh the `plex-advertisement` ExternalSecret, and restart Plex.

1. Get the login link in a private terminal. Don't restart the pod first. Alloy
   leaves this container's [logs](#tailscale-logs) out of Loki.

   ```sh
   kubectl -n friends-media logs deploy/friends-media -c tailscale | grep -F login.tailscale.com
   ```

1. Open the link as the tailnet admin and approve the device. Check that it shows
   `tag:friends-media`, and that `https://<device-name>:8443/` opens Seerr from your
   own device.
1. [Share](https://tailscale.com/docs/features/sharing) only this device with the
   people in `group:plex`, and send them that address privately. They still sign in
   to Seerr and Plex.
1. From a friend's device, check a Seerr sign-in and request, that Plex plays a
   video, and that no other port answers.

If the device's volume is lost, remove the old device before you share its
replacement.

### Undo

1. Remove the `lan-gateways` rule from Talos. This closes every gateway.
1. Apply the router role with the flag off. It removes the gateway DNS records, routes and permits, and the qBittorrent WAN peer forwards.
   The gateway address drops remain.
1. Remove the gateways from Git, and then the base policies.

## Home monitoring alerts

Grafana is at `https://grafana.local.elmurphy.com` on the `admin` gateway. If the gateway is
down, run `kubectl -n monitoring port-forward svc/metrics-grafana 3000:80`.

Alerts show in Grafana, and nothing sends them to you. Most come from
kube-prometheus-stack and link to the
[upstream runbooks](https://runbooks.prometheus-operator.dev/). The alerts below are the
ones this repo adds, because the stock set doesn't cover them.

If something looks wrong but no alert is firing, check Prometheus Targets. A target that
is missing altogether usually raises no alert; `HomeProxmoxUnreachable` checks for absence.

| Alert | Check and respond |
| --- | --- |
| HomeLVMPoolFilling | Check data and metadata with `lvs` in the OpenEBS node plugin container. Free space inside a volume isn't free space in the pool. Stop new writers and snapshots until there's room. |
| HomeLVMPoolMetricsMissing | Look for a leftover `VolumeSnapshot` first. OpenEBS LVM 1.10.1 [exports no volume metrics][lvm-collector] while any snapshot exists. |
| HomeBackupUnhealthy | Read the `ReplicationSource` conditions, then the mover Job's logs. Fix the cause, run the backup again, and restore from it. A deleted `ReplicationSource` raises no alert. `ResourceExhausted` on a `volsync-*-src` claim, with space free in the pool, means the source volume has never been formatted. Mount it once in a pod, then delete the stuck `volsync-*-src` snapshot and claim and the mover Job. |
| HomeCertificateExpiring | Check the certificate's issuer, order, and challenge. To see what a client receives, run `openssl s_client -connect <address>:443 -servername <name>`. |
| HomeLogLinesLost | The `reason` label says why. Loki's own rate-limit count is left out, because Alloy retries those lines. If the reason is `rate_limited`, the retries ran out. Find the noisy source before raising a limit. |
| HomeProxmoxUnreachable | Check the `proxmox-exporter` target and pod. A missing target, broken route, TLS failure, invalid token, or offline node all trigger this alert. After changing the token in 1Password, refresh the `proxmox-exporter` ExternalSecret and restart the exporter and Grafana. If the Proxmox CA changes, update the `proxmox-ca` ConfigMap. If the Talos VM is also down, there is no alert. |
| HomeProxmoxStorageFilling | Compare the alert's `storage/<node>/<store>` with the PVE storage summary. Check the backing pool and free up space before the next backup. This checks capacity, not SMART, ZFS health, or availability. |
| HomeProxmoxMemoryHigh | Compare the alert with PVE Summary, `free -h`, and swap use. Check guest allocations and ZFS ARC before growing or starting a guest. This measures reported usage, not memory pressure. |

Grafana also reads the Proxmox API itself, through its Infinity plugin. It checks every 10
minutes for a failing or worn-out drive, an unhealthy ZFS pool, and a nightly VM backup that
failed or hasn't run for 30 hours. If Proxmox doesn't answer, Grafana raises `DatasourceError`
instead. These rules are in `kubernetes/monitoring/controllers/metrics.yaml`.

These problems raise no alert here:

- **A failed Flux deployment:** run `kubectl get gitrepositories,kustomizations,helmreleases -A` after each merge.
- **A dead server:** nothing outside the cluster watches it.
- **Logs written while Alloy restarts:** some can be missed or repeated, because Alloy keeps
  its read positions in temporary storage.

### Tailscale logs

Alloy excludes the `tailscale` containers in `tailnet-router` and
`friends-media`. A harmless router-container test line did not reach Loki;
a control from another pod did. The rule also covers `friends-media`; the router test doesn't verify the shared device. Kubernetes events remain configured for collection from
both namespaces.
Entries from before the exclusion age out under Loki's seven-day retention.

Use `kubectl logs` on the Deployment in the corresponding namespace with
`-c tailscale` in a private terminal. Don't paste login URLs. Direct logs
from replaced pods may be lost.

### Disk speed during a backup

Graph this while a real backup runs. It must stay below 0.010 seconds:

```promql
histogram_quantile(0.99, sum by (le) (rate(etcd_disk_wal_fsync_duration_seconds_bucket[5m])))
```

[lvm-collector]: https://github.com/openebs/lvm-localpv/blob/v1.10.1/pkg/collector/lv_collector.go

## Restore app data

Use this after a [rebuild](#rebuild), or to put one app back to an earlier
night. It restores app volumes from Backblaze into the volumes the apps already use.

**Choose a restore time before the rebuild.** VolSync can [start the first
backup immediately](https://github.com/backube/volsync/blob/v0.17.0/internal/controller/statemachine/machine.go#L96-L107),
before the nightly schedule. The newest snapshot may contain an empty volume.
[Daily retention](kubernetes/components/backup/replication-source.yaml) keeps
30 daily snapshots, not every backup taken that day. Keep clients out until
the restore is verified: an empty app may let its first visitor set it up.

### Restore prerequisites

- Raise Backblaze's [daily download caps](CONTRIBUTING.md#backblaze-caps).
- Use the working kubeconfig from installation or an existing authorised
  context. The [install shell](#set-up-the-shell) alone sets an empty
  kubeconfig path. If necessary, open the tunnel, retrieve the saved Talos
  secrets, regenerate the config, and run only the kubeconfig and
  `set-cluster` steps, **not** installation or bootstrap.
- Confirm `kubectl get nodes` shows `talos-home` and the expected cluster.
  Keep client traffic blocked until you verify the restored data.
- Avoid 00:30 to 06:00, when the nightly backups run.

### Rehearse without replacing live data

Restore to a separate empty claim rather than to the live claim. Check space
for the claim, snapshot and mover cache, and use the mover settings from the
app's `backup.yaml`. Compare the restic snapshot ID saved by the backup mover
with the ID read by the restore mover: `restoreAsOf` alone does not prove which
snapshot was restored. A local storage snapshot does not prove off-site recovery.

### Capture a Nextcloud recovery set

Use an approved window outside scheduled backups. The three nightly
[VolSync jobs](kubernetes/apps/nextcloud/backup.yaml) and the [TrueNAS
copy](CONTRIBUTING.md#protection) are independent. Keep them as fallbacks.
This procedure stops **all** writers and waits for three uploads. Rehearse
it and set an outage deadline before using it in production.

1. Use Bash with `set -o pipefail`. Run one step at a time. On error or
   timeout, skip to **Resume**. Check context, revision, storage and B2 caps.
   Record the image digests, current replica counts, triggers and suspension
   flags privately. Start only with all four deployments healthy at one
   replica, Flux reconciled, no sync or restore running, and no pending
   changes. Save a known file's checksum and sharing permissions for the test.
   Drain Office sessions, block clients, then enable [maintenance
   mode](https://github.com/nextcloud/documentation/blob/stable35/admin_manual/maintenance/backup.rst).

   ```sh
   kubectl -n flux-system patch kustomization nextcloud --field-manager=flux --type=merge -p '{"spec":{"suspend":true}}'
   kubectl -n nextcloud patch helmrelease nextcloud --field-manager=flux --type=merge -p '{"spec":{"suspend":true}}'
   kubectl -n nextcloud exec deploy/nextcloud-web -c app -- su -p www-data -s /bin/sh -c 'php /var/www/html/occ maintenance:mode --on'
   ```

1. Confirm both suspensions took effect. Wait for active requests and cron
   work to finish. Cron shares the web pod. Stop writers before the stores.

   ```sh
   kubectl -n nextcloud scale deploy nextcloud-office nextcloud-web --replicas=0
   kubectl -n nextcloud wait pod -l 'app.kubernetes.io/controller in (office,web)' --for=delete --timeout=5m
   kubectl -n nextcloud scale deploy nextcloud-postgres nextcloud-redis --replicas=0
   kubectl -n nextcloud wait pod -l app.kubernetes.io/instance=nextcloud --for=delete --timeout=5m
   ```

1. Confirm clean database and Redis shutdown and no other NFS writers.
   Set `SET="nextcloud-$(date -u +%Y%m%dT%H%M%SZ)"` after shutdown.
   In TrueNAS, snapshot `slow/nextcloud` with the name in `$SET`. Record the
   snapshot ID. It must contain `nextcloud-data/.ncdata`. Don't use a later
   copy of the live share.
1. Set `SOURCE=nextcloud-html` and run the block below. Repeat with
   `SOURCE=nextcloud-database`, then `SOURCE=nextcloud-cache`. Keep the same `SET`.
   [A manual trigger can label an already running sync](https://github.com/backube/volsync/blob/v0.17.0/docs/usage/triggers.rst);
   require an idle source and verify the sync started after shutdown.
   VolSync [clears the start time on completion](https://github.com/backube/volsync/blob/v0.17.0/internal/controller/statemachine/machine.go#L199-L218).
   If you miss it or the check doesn't print `true`, reject the set and resume.

   ```sh
   kubectl -n nextcloud wait "replicationsource/${SOURCE:?}" --for=condition=Synchronizing=false --timeout=60s
   kubectl -n nextcloud patch "replicationsource/$SOURCE" --type=merge --field-manager=flux \
     -p "$(jq -nc --arg id "${SET:?}" '{spec:{trigger:{schedule:null,manual:$id}}}')"
   kubectl -n nextcloud wait "replicationsource/$SOURCE" --for=jsonpath='{.status.lastSyncStartTime}' --timeout=60s -o json |
     jq -e --arg id "$SET" '.spec.trigger.manual == $id and
       (.status.lastSyncStartTime | fromdateiso8601) >= ($id | strptime("nextcloud-%Y%m%dT%H%M%SZ") | mktime)'
   kubectl -n nextcloud wait "replicationsource/$SOURCE" --for=jsonpath='{.status.lastManualSync}'="$SET" --timeout=60m
   ```

1. Require all three results for this run. Record each **new restic snapshot
   ID** and its UTC time from the repository or mover logs. Missing IDs,
   empty backups or an unmatched TrueNAS snapshot invalidate the set.

   ```sh
   kubectl -n nextcloud get replicationsources -o json | jq -e --arg id "${SET:?}" '
     (.items | map(.metadata.name) | sort) == ["nextcloud-cache","nextcloud-database","nextcloud-html"] and
     all(.items[]; .spec.sourcePVC == .metadata.name and .spec.trigger.manual == $id and
       .status.lastManualSync == $id and .status.latestMoverStatus.result == "Successful" and
       (.status.lastSyncTime | fromdateiso8601) >= ($id | strptime("nextcloud-%Y%m%dT%H%M%SZ") | mktime))'
   ```

1. **Resume, including after an aborted capture.** Mark any incomplete set
   unusable. Let active movers finish. Restore each original `spec.trigger`
   from Git, removing `manual` in the same edit. Never leave an empty trigger:
   it requests continuous replication. Start PostgreSQL and Redis first,
   wait for readiness, then start web and Office. If shutdown failed partway,
   inspect the actual replicas before continuing.

   ```sh
   kubectl -n nextcloud scale deploy nextcloud-postgres nextcloud-redis --replicas=1
   kubectl -n nextcloud wait deploy/nextcloud-postgres deploy/nextcloud-redis --for=condition=Available --timeout=5m
   kubectl -n nextcloud scale deploy nextcloud-web nextcloud-office --replicas=1
   ```

   Wait for the web container to start. Confirm the restore guards passed
   and that this window enabled maintenance before turning it off.

   ```sh
   kubectl -n nextcloud exec deploy/nextcloud-web -c app -- su -p www-data -s /bin/sh -c 'php /var/www/html/occ maintenance:mode --off'
   kubectl -n nextcloud patch helmrelease nextcloud --field-manager=flux --type=merge -p '{"spec":{"suspend":false}}'
   kubectl -n flux-system patch kustomization nextcloud --field-manager=flux --type=merge -p '{"spec":{"suspend":false}}'
   ```

   Verify reconciliation, all four deployments and the three next sync
   times before reopening access. If startup fails, keep traffic blocked;
   don't bypass the restore guards.
1. Copy the frozen TrueNAS snapshot via a read-only clone to a separate,
   encrypted B2 prefix named for the set. Preserve ACL and ownership records
   separately. Verify the copy. Daily restic retention can discard an earlier
   same-day snapshot. For longer retention, [copy the selected IDs](https://restic.readthedocs.io/en/stable/045_working_with_repos.html#copying-snapshots-between-repositories)
   into independent repositories before the next run and record the new IDs.
   Don't rely on this set until the following test passes.

### Test the Nextcloud set in isolation

1. Use a disposable cluster with a separate kubeconfig. Verify its identity
   before issuing any commands. Block production routes, production NFS,
   notifications and clients. Do not install Flux or scheduled backup jobs.
   Use the captured versions and matching secrets. Don't apply the
   production [PV](kubernetes/apps/nextcloud/storage.yaml):
   it points at live data. Keep all four deployments at zero.
1. Restore the encrypted files to a new dataset with the original ACLs and
   ownership. Bind `nextcloud-files` only to its isolated `nextcloud-data`
   export. Restore the three restic IDs into empty claims of the same sizes.
   Use the [snapshot ID checks](#restore-a-volume) and [top folder modes](#top-folders),
   not the live replacement or resume commands.
1. Start the stores, then web and Office as above, **without resuming Flux**.
   Stop if the marker, PostgreSQL major version or Redis AOF checks fail.
   Turn off maintenance only in the isolated copy. Require this check to
   print `true`:

   ```sh
   kubectl -n nextcloud exec deploy/nextcloud-web -c app -- \
     su -p www-data -s /bin/sh -c 'php /var/www/html/occ status --output=json' |
     jq -e '.installed == true and .maintenance == false and .needsDbUpgrade == false'
   ```

1. Through the isolated service, sign in, download the known file and
   compare its checksum. Verify the share works for the intended user and
   not for an unrelated user. Upload a test file, restart the test web pod
   and download it again. Record both checksums and the four backup IDs
   privately. A successful volume restore alone doesn't pass this test.

### Restore a volume

1. List the volumes that have backups:

   ```sh
   kubectl get replicationsource -A
   ```

1. Name the volume, its app, and the Flux step that installs the app. `BEFORE` is a UTC time
   before the rebuild or the damage:

   ```sh
   NS=arrs SOURCE=radarr-data APP=radarr STEP=arrs BEFORE=2026-12-30T00:00:00Z
   ```

1. Stop the app, and stop Flux from starting it again. Keep `--field-manager=flux`: without it,
   Flux undoes the pause and can start the app during the restore. If the app has more than
   one deployment, all of them stop:

   ```sh
   kubectl -n flux-system patch kustomization "$STEP" --type merge --field-manager=flux -p '{"spec":{"suspend":true}}'
   kubectl -n "$NS" patch helmrelease "$APP" --type merge --field-manager=flux -p '{"spec":{"suspend":true}}'
   kubectl -n "$NS" scale deployment -l "app.kubernetes.io/instance=$APP" --replicas=0
   kubectl -n "$NS" wait pod -l "app.kubernetes.io/instance=$APP" --for=delete --timeout=5m
   ```

1. Record the expected restic snapshot ID and timestamp from the backup
   logs or repository. Confirm it on a separate claim first. This next step
   **replaces** the live contents and deletes files absent from the backup.
   Generate a fresh trigger for each attempt:

   ```sh
   RUN="restore-$(date -u +%Y%m%dT%H%M%SZ)"
   kubectl -n "$NS" get replicationsource "$SOURCE" -o json |
     jq --arg before "$BEFORE" --arg run "$RUN" '{
       apiVersion,
       kind: "ReplicationDestination",
       metadata: {name: (.metadata.name + "-restore"), namespace: .metadata.namespace},
       spec: {
         trigger: {manual: $run},
         restic: ((.spec.restic | {repository, cacheStorageClassName, cacheCapacity,
             moverPodLabels, moverSecurityContext, moverResources}) + {
           destinationPVC: .spec.sourcePVC,
           copyMethod: "Direct",
           restoreAsOf: $before,
           enableFileDeletion: true
         })
       }
     }' | kubectl apply -f -
   kubectl -n "$NS" wait "replicationdestination/$SOURCE-restore" --timeout=60m \
     --for=jsonpath='{.status.lastManualSync}'="$RUN"
   kubectl -n "$NS" get replicationdestination "$SOURCE-restore" \
     -o json | jq '.status.latestMoverStatus | {result, logs}'
   ```

   Stop unless this run reports `Successful` **and** its mover logs show
   `Selected restic snapshot with id:` followed by the expected ID. Check
   mover logs in Loki for that attempt: VolSync's [status filter](https://github.com/backube/volsync/blob/v0.17.0/internal/controller/mover/restic/logfilter.go)
   omits the selection line. [VolSync 0.17.0](https://github.com/backube/volsync/blob/v0.17.0/mover-restic/entry.sh#L342-L356)
   can exit successfully with `No eligible snapshots found`. Verify the
   restored files before restarting. Repeat for every volume, recording each ID.

   A common cutoff does **not** give atomic recovery. For Nextcloud use
   a [coordinated set](#capture-a-nextcloud-recovery-set) and verify all
   four members in isolation before serving users.

1. For Plex and Nextcloud, fix the [top folder](#top-folders).
1. Start the app:

   ```sh
   kubectl -n "$NS" patch helmrelease "$APP" --type merge --field-manager=flux -p '{"spec":{"suspend":false}}'
   kubectl -n flux-system patch kustomization "$STEP" --type merge --field-manager=flux -p '{"spec":{"suspend":false}}'
   kubectl -n "$NS" scale deployment -l "app.kubernetes.io/instance=$APP" --replicas=1
   ```

1. Check that the app shows your data. Then delete each restore destination:

   ```sh
   kubectl -n "$NS" delete replicationdestination "$SOURCE-restore"
   ```

### Top folders

A restore doesn't set the owner and mode of a volume's top folder. Most apps don't mind. For
these, set them from a root pod that mounts the volume, before you start the app. Don't use
`-R`:

| Volume | Owner | Mode |
| --- | --- | --- |
| `plex-data` | `1000:1000` | `755` |
| `nextcloud-html` | `33:33` | `1777` |
| `nextcloud-database` | `999:999` | `1777` |
| `nextcloud-cache` | `999:999` | `755` |

### Data restored another way

- **Immich's database** comes from the nightly dump beside the photos on TrueNAS. Follow
  [Immich's restore steps](https://docs.immich.app/administration/backup-and-restore/).
- **Photos, Nextcloud files, audiobooks, and music** are on TrueNAS, so a cluster rebuild
  doesn't touch them. If TrueNAS is lost, use the
  [recovery kit](#restore-files-from-backblaze). Restore Nextcloud's files and
  volumes from the same night.
- **Tailscale identities** have no backup. [Approve the router](#away-from-home) and [replace the shared device](#share-plex-and-seerr-with-friends).

## Recovery kit

A paper copy, kept outside the house, of what you need to get your data back without
the server, the laptop, or a 1Password login. This repository is public, so this page
lists what to print and never the values.

### Back up and recover state

After each apply, import or other state change, wait for the writer to exit.
Save the changed root's exact `terraform.tfstate` file. The three roots are
`tofu/proxmox/`, `tofu/network/` and `tofu/talos/`. Don't substitute a plan,
`.backup`, the provider lock file or the working directory under `.terraform/`.

Before stopping VM 111 after controller changes, download a
[UniFi backup](https://help.ui.com/hc/en-us/articles/360008976393)
from Settings → Control Plane → Backups. Record the backup type and server
version. A new VM 111 image isn't part of the off-site VM sync.

Use a restricted 1Password vault that the cluster can't read. Check
[available storage](https://support.1password.com/files/) first. Create
a separate dated [Document](https://developer.1password.com/docs/cli/reference/management-commands/document/)
per file. Keep the previous verified set. For example, from the repo root
with `RECOVERY_VAULT` set to the private vault ID:

```sh
umask 077
op document create tofu/talos/terraform.tfstate --vault "${RECOVERY_VAULT:?}" \
  --title "tofu/talos state $(date -u +%Y%m%dT%H%M%SZ)"
```

Record the item ID, root, Git revision, tool version and SHA-256 privately.
Download each new item to a fresh private directory and compare it with
the original while writes are still paused. For example:

```sh
staging=$(mktemp -d) &&
  op document get "${DOCUMENT_ID:?}" --vault "${RECOVERY_VAULT:?}" \
    --out-file "$staging/terraform.tfstate" &&
  cmp tofu/talos/terraform.tfstate "$staging/terraform.tfstate"
```

Keep an independent encrypted copy, including any export that doesn't fit.
Put its location and recovery instructions in the paper kit. Rehearse on
another machine without the original checkout.

To recover, verify the downloaded files against the recorded checksums.
Restore each state to its own root with mode 0600. Never overwrite a newer
state. For pre-cutover Proxmox or UniFi state, use the
[migration runbook](CONTRIBUTING.md#migrate-existing-terraform-state) before
restoring to the operational checkout. Restore the controller **before**
planning `tofu/network/`: the state refers to existing UniFi object IDs.
Initialize each root with `tofu init -lockfile=readonly`, list its state and
review the plan. Stop on unexpected creates, replacements or deletes. Remove
private staging copies after verification or recovery.

### What to print

| Item | Where it is now | Needed for |
| --- | --- | --- |
| 1Password Emergency Kit, account password, and recovery code | Your 1Password account | Everything else |
| Backblaze login and two-factor recovery codes | Your Backblaze account | Raising the download caps, or making a new key |
| Email login and recovery codes | Your email provider | Resetting any other account |
| GitHub, Cloudflare, and Tailscale recovery codes | Each account | Git, DNS, and remote access |
| `backblaze-home-files`: bucket, key ID, application key, encryption password, and salt | 1Password, `homelab` | Photos, Nextcloud files, audiobooks, and music |
| `app-backups`: bucket, password, key ID, and application key | 1Password, `home-kubernetes` | App data. Each volume's restic repository is `b2:<bucket>:apps/<volume claim name>`. |
| `talos-home-secrets` | 1Password, `homelab` | Rebuilding the cluster with the same identity |
| Ansible vault password | `ansible/.vaultpass` on the laptop | Router and host settings |

The encryption password and salt can't be reset. Without them, the files in Backblaze
can't be read by anyone.

Print the kit again whenever one of these values changes. Don't save it as a file or send
it to a shared printer that keeps copies.

### Restore files from Backblaze

You need a computer with [rclone](https://rclone.org/downloads/) and Bash. First raise the
[daily download caps](CONTRIBUTING.md#backblaze-caps).

1. Enter the values from the kit. Nothing shows as you type:

   ```bash
   {
     read -rsp 'Bucket: ' BUCKET; echo
     read -rsp 'Key ID: ' KEY_ID; echo
     read -rsp 'Application key: ' APP_KEY; echo
     read -rsp 'Encryption password: ' PASSWORD; echo
     read -rsp 'Encryption salt: ' SALT; echo
   }
   ```

1. Set up the connection for this shell only:

   ```bash
   export RCLONE_CONFIG_B2_TYPE=b2
   export RCLONE_CONFIG_B2_ACCOUNT="$KEY_ID"
   export RCLONE_CONFIG_B2_KEY="$APP_KEY"
   export RCLONE_CONFIG_FILES_TYPE=crypt
   export RCLONE_CONFIG_FILES_REMOTE="b2:$BUCKET"
   export RCLONE_CONFIG_FILES_FILENAME_ENCRYPTION=off
   export RCLONE_CONFIG_FILES_DIRECTORY_NAME_ENCRYPTION=false
   export RCLONE_CONFIG_FILES_PASSWORD="$(printf '%s' "$PASSWORD" | rclone obscure -)"
   export RCLONE_CONFIG_FILES_PASSWORD2="$(printf '%s' "$SALT" | rclone obscure -)"
   ```

1. List the folders, and then copy one:

   ```bash
   rclone lsd files:
   rclone copy files:nextcloud "${RESTORE_DIR:?choose an empty directory outside Git}" --progress
   ```

The folders are `nextcloud`, `photos`, `audiobooks`, and `music`. File permissions aren't
restored. To get back a file that was changed or deleted in the last 30 days, add
`--b2-version-at` with a time from before the change.

## License

[MIT](LICENSE). The font in the header uses the [SIL Open Font License](docs/images/LICENSE-Monaspace.txt).
