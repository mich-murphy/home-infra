# Gateways and network policy

| Gateway | Router DNS | Tailscale and public DNS | Who connects directly |
| --- | --- | --- | --- |
| `home` | 10.77.80.11 | 10.77.80.11 | Nobody: Tailscale only |
| `media` | 10.77.80.20 | 10.77.80.21 | DFLT, KDS and MGMT to .20, KDS also to .21 |
| `admin` | 10.77.80.30 | 10.77.80.30 | MGMT |

The router and each gateway's source ranges keep the networks apart. Talos can't, because
it doesn't see which gateway address a request used.

## Turn the gateways on

1. Export the router's configuration, and keep the OOB port free for recovery.
1. Confirm the three Gateways are `Programmed`, the certificate is `Ready`,
   and no gateway Service has a node port.
1. Apply the router role with `routeros_enable_cluster_gateways` enabled to
   install the routes, DNS records and firewall rules.
1. Apply `talos/firewall.patch.yaml`, and then run the checks below.

## Check who can reach what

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

### qBittorrent peers

The qBittorrent web route is separate from the peer listener. With the gateways
on, the router forwards WAN TCP and UDP port 25565 to the peer VIP at
`10.77.80.40` through Talos and drops other forwarded traffic to that VIP.
After a router or node change, check both transports from outside the LAN and
confirm that the web UI port is not reachable through the peer address.

## Away from home

The `tailnet-router` pod advertises 10.77.80.11, 10.77.80.21, 10.77.80.30, and the
node, 10.77.20.20, to the tailnet. The policy in `mich-murphy/tailscale-acl` decides which devices can use them.
The pod keeps its identity on a volume, so it joins once. If that volume is lost:

1. Get the login link in a private terminal. Alloy excludes the `tailscale`
   containers in both `tailnet-router` and `friends-media`; use `kubectl logs`,
   not Loki. See [the log exception](monitoring.md#tailscale-logs). Don't
   restart the router pod or node just to retrieve the existing link.

   ```sh
   kubectl -n tailnet-router logs deploy/tailnet-router -c tailscale | grep -F login.tailscale.com
   ```

1. Open it as the tailnet admin and approve the device. It joins as `tag:gateways`, and
   its routes are approved automatically.

The pod may reach only the gateways, apps in namespaces with an access class, the
Kubernetes API, TrueNAS's web page, DNS, and the internet. It may also use UDP 41641 to
MGMT, DFLT, and KDS, so devices at home connect to it directly and not through a slow relay. Give every app an ingress rule, because without one the pod could skip the gateway
and connect to it directly.

### Use kubectl over Tailscale

Only `laptop` and `macbook` can reach the Kubernetes API this way, on TCP 6443. They still
need a Kubernetes login. Point it at the node:

```sh
kubectl config set-cluster talos-home --server=https://10.77.20.20:6443
```

While Tailscale is on, these devices reach the node only through Tailscale, even at home.
For `talosctl`, or if the router pod is down, use the
[SSH tunnel through Proxmox](install-cluster.md#set-up-the-shell).

## Add an app

- Label its namespace and routes with `access.elmurphy.com/class`. CI rejects a route
  whose class, namespace, and gateway don't match, but it can't tell that an admin app was
  given the wrong class.
- Copy Grafana's route and its ingress rule from `kubernetes/monitoring/configs/route.yaml`.
  All gateways share one redirect from HTTP to HTTPS, so don't add one for the app.
  In the rule for the `ingress` identity, allow only the port the app's pod listens on.
- Pods can use only DNS until a policy allows more. For internet access, copy the ranges in
  `kubernetes/apps/miniflux/network-policy.yaml`, which leave out home networks.
- Use the `app-data` storage class. It keeps the volume if its claim is deleted.

## Pods that need a gateway

Except for `tailnet-router`, pods can't use any gateway. Over plain HTTP they still get the redirect, which carries no
app content. An app that logs in through Pocket ID needs an exception to
`no-pods-through-gateways`. Limit it to that app, and allow only Pocket ID in the app's own
egress policy, because Cilium decides by the pods behind the gateway and not by its address.

## TrueNAS web page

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

## Share Plex and Seerr with friends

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
   leaves this container's [logs](monitoring.md#tailscale-logs) out of Loki.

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

## Undo

1. Remove the `lan-gateways` rule from Talos. This closes every gateway.
1. Apply the router role with the flag off. It removes the gateway DNS records, routes and permits, and the qBittorrent WAN peer forwards.
   The gateway address drops remain.
1. Remove the gateways from Git, and then the base policies.
