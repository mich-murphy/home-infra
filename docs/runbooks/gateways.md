# Gateways and network policy

| Door | Router DNS | Tailnet / public DNS | Direct clients |
| --- | --- | --- | --- |
| home | 10.77.80.10 | 10.77.80.11 | DFLT to .10 |
| media | 10.77.80.20 | 10.77.80.21 | DFLT and KDS to .20; KDS also to .21 |
| admin | 10.77.80.30 | 10.77.80.30 | MGMT only |

## Apply in this order, only after review

1. Approve these IPs and check for overlapping routes, VPN routes, static DNS, NAT and services.
   Reserve all five VIPs. Back up the router and keep OOB and MGMT recovery open. Leave Talos
   80/443 closed, no WAN forwards, no public DNS changes and no tailnet routes or grants.
2. Apply the router role with both gateway flags false. This also replaces the Docker DNS wildcard
   with one record per app, so check that every app name still resolves on the main Wi-Fi. Inspect the actual forward chain: all
   five explicit drops precede egress permits; no earlier unmanaged accept, dstnat or untracked
   path can bypass them. Remove stale VIP conntrack/FastTrack entries before opening access.
3. Flux applies the base policies and the gateways as soon as they are on `main`. That opens
   nothing by itself: Talos blocks 80/443 and the router has no routes until step 5.
   Apply `network-policy` through Flux after platform/secrets/storage. If the storage trial is
   still in use, apply its new `network-policy.yaml` **before** base egress isolation; verify its
   VolSync jobs still reach B2. Reconcile the gateway step after policy and issuers.
4. Confirm Cilium has realized both base policies, all platform controllers are healthy, and
   certificates are Ready. Check all three GatewayClasses Accepted and Gateways Programmed,
   all VIPs present, and the generated Services' source ranges, disabled NodePort allocation,
   and absence of nodePorts. No real admin HTTPRoute may be installed without login enforcement.
5. Enable `routeros_enable_cluster_gateways` (keep it set on subsequent role runs). With Talos
   still closed, inspect the exact permit/drop order and five active /32 routes via 10.77.20.20.
   Then apply the Talos patch through MGMT; it admits 80/443 from MGMT, DFLT and KDS only. The
   router and Gateway source ranges enforce separation: Talos cannot distinguish destinations.
   Before applying, confirm there is no unintended node listener or hostPort on 80/443.
6. Apply `kubernetes/apps/gateway-test` manually with Kustomize; Flux does not apply it. Run the
   IP tests first using SNI (`curl --resolve NAME:443:VIP https://NAME/v1/health`). Then run the
   router role with both flags true to add the three test records.
   For the KDS DNS test only, add a DNS-only public A for `gateway-test-media.local.elmurphy.com`
   to .21 after approval. No public home/admin test record is needed. Stop if any negative fails.

Ordinary pod egress starts DNS-only; add Cilium policies for specific destinations/ports. For
app ingress copy the fixture's ingress policy (`ingress` identity, no ports); add only required
peers. Copy its HTTPS and HTTP-redirect routes per app so unknown hostnames do not redirect. For internet-only HTTPS copy the storage-trial CIDR exclusions with the app's own selector.
Keep app users out of trusted platform namespaces; enforce restricted Pod Security and no app
host networking, host ports, privilege or NodePorts. Controllers retain ordinary platform access;
the shared ingress deny covers platform pods too, including gateway-based health probes from pods.
MGMT can directly probe only admin; decide the Proxmox blackbox path for home/media separately.

**Known gap:** `no-pods-through-gateways` stops pods reaching any app (403), but a plain HTTP
request still gets the 308 redirect, because no backend is involved. It carries no app content.

**When Pocket ID moves:** apps that log in through it need one gateway. Add
`{key: k8s:access.elmurphy.com/gateway-client, operator: DoesNotExist}` to the peer selector in
`no-pods-through-gateways`, set that label in the app's pod template, and allow the Pocket ID pods
in the app's egress policy. Cilium decides by the backend pods, not the gateway address. The label
alone opens every gateway to a pod with no egress policy, so never use it in the platform
namespaces that `workload-dns-only` leaves out. Talos must also admit pods on the gateway port.

**Later, unverified:** The Tailscale subnet-router pod advertises only .11, .21 and .30 as /32s.
Before approving advertisements or opening Talos to pod 80/443, install and review destination-
and port-specific grants, with .30 owner devices only and friends .21 only; validate owner/shared
access exactly as designed. Exclude only the managed proxy workload's exact namespace AND stable
identity from the Cilium deny (do not exempt its whole namespace or add an overriding allow).
Explicitly allow that proxy control/transport traffic plus the intended backend endpoints in its
egress policy. With default SNAT/userspace proxying, expect the gateway and appended XFF to see
its pod IP, not the tailnet IP; verify this and source-range bypass before relying on it. Keep
80/443 from `10.244.0.0/16` closed until those controls are proven in the isolated lab.

## C5 checks (manual, not run)

1. Test new connections on ports 80 and 443 to **all five** VIPs, including with DNS bypassed.
   DFLT passes .10/.20 only; KDS .20/.21 only; MGMT .30 only; guest, SRV and WAN none.
   Any response on a forbidden VIP fails (even TLS, redirect or 404). An allowed VIP redirects
   HTTP to the same HTTPS host/path (308), presents the wildcard cert and gives HTTP 200 for
   `/v1/health` with the matching host. Compare test A records to the table and confirm an old
   Docker app still gets docker-host's address; KDS must get .21 through the filtered resolver.
2. From DFLT send admin SNI/Host to media .20; from KDS repeat on .21. Expect 404 on both ports, not
   the admin fixture. Temporarily change the admin fixture HTTPRoute parent to `media` (keep
   `https` and the admin namespace), wait for fresh status, expect `Accepted=False`, reason
   `NotAllowedByListeners`. Restore the admin parent and confirm it works from MGMT only.
3. In a restricted, unlabelled test namespace without a local egress policy, start the repo's
   pinned BusyBox without a token. `nslookup kubernetes.default.svc.cluster.local` must succeed.
   Try TCP to all VIPs on 80/443, 10.77.20.101 on 2049/443, node 10.77.20.20 on 6443/50000,
   and the resolved Kubernetes service IP on 443. Also temporarily expose the media fixture
   as a NodePort Service on the isolated VM and try the allocated port on the node. Record
   Hubble policy verdicts and confirm its EndpointSlice is healthy; a missing listener is not
   a pass. Fail on any forbidden TCP connection, except the 308 redirect on port 80, or a gateway policy-generated HTTP 403
   or TLS denial with a confirmed policy verdict. Remove the test Service and probe namespace.
4. From DFLT on media .20, connect to `wss://gateway-test-media.local.elmurphy.com/c5/ws` with
   `websocat`. Publish a unique message by POST to `/c5`; pass on upgrade and receipt of that
   message. PUT a 100 MiB file to `/c5` with curl `-T` and `Filename: c5.bin`; download its
   returned `attachment.url` and compare SHA-256. Pass on successful transfer and equal hashes.
5. Restart router and node separately (approved window); after each restart repeat 1–4. Pass
   only if the same positives and negatives hold without a config repair.
6. Deferred C5: owner, friend and shared-user grants; phone with Tailscale on reaching real
   Immich directly; and Pocket ID outage (new logins fail and old sessions expire within a day).
   Repeat the restart tests with these paths once they exist. These checks alone can't close C5.

## Undo

Close Talos 80/443 first, then remove the test route namespaces and public test record. Reconcile
router flags false to withdraw permits, routes and overrides; leave the explicit drops in force.
Clear test DNS caches and VIP connection state. Remove the Flux-managed gateways with pruning
while the guard is still in force and verify Services/VIPs are gone before removing base policies.
Revert only the `lan-gateways` Talos rule, not the API, storage or monitoring patches.
