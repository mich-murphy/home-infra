# Pocket ID cutover

Move last of the small apps, alone. Keep independent administrative access
throughout, and move or retire Docker Portainer, Beszel and Immich as OIDC
callers (or prove replacement login). Docker cannot reach the new gateway.
Inventory all remaining clients; keep the issuer, origin, passkeys and keys.

Use the [shared Git cutover](kubernetes-migration.md#how-one-app-moves), except for the Docker bootstrap fence
below. Keep the app off until live-data parity and a verified off-site
restore. An empty Pocket ID instance can allow first-visitor setup.

## Fence Docker bootstrap and prepare callers

Pocket ID is in `docker/init/compose.yml`, not Portainer. Record and pause
all `docker-host` Ansible runs. Its bootstrap task copies this file to
`/srv/init` and runs Compose `present` with `remove_orphans`; its verify task
iterates `docker_bootstrap_containers` and requires Pocket ID running and
healthy. **Do not run that play to install the fence.** Keep it blocked for
rollback retention unless a reviewed role change makes both the Compose
profile and the verification inventory agree. Ignoring the verify failure
would not prevent earlier reconciliation of `init`.

Use `profiles: [pocket-id-rollback]` in the shared bootstrap Compose file.
Review the explicit service list with and without the profile; only the
rollback list may include Pocket ID. Do not run Compose `up` to install the
fence or stop the whole bootstrap stack. Keep bootstrap reconciliation held
until the role and its checks agree with the selected writer.

Stage the caller change in a separately reversible Git commit. For retained
Immich, in `no-pods-through-gateways` replace the existing single source
selector with this union: all namespaces except `tailnet-router` and `immich`;
`immich` namespace with instance **NotIn** `[immich]`; `immich` namespace with
controller **NotIn** `[app]`. Keep the `Exists` namespace match on the first
selector and use `k8s:` label keys as in the policy. Only the `immich/app`
workload should escape this deny. In Immich's `immich-app` policy add egress
to namespace `pocket-id`, instance `pocket-id`, controller `app`, TCP 1411;
keep the previous Docker HTTPS exception if already in use. Neither an allow
alone nor a namespace-wide carve-out is sufficient.

For the private OIDC test, after the new route is up and clients are frozen,
point **only the Immich app pod** at the new issuer path: read the `cilium-gateway-home` Service ClusterIP and add a
`hostAliases` entry under `controllers.app.pod` in its release for
`pocket-id.local.elmurphy.com`. This preserves TLS and issuer matching; do
not pin the public A or use a different OIDC issuer. Stage any other actual
caller separately by exact workload selector and record its inverse. Do not
proceed if the caller's real discovery/token exchange or unrelated-pod and
wrong-backend denials cannot be proved. Keep the private name override only
as long as necessary; remove it only after normal cluster DNS works from
that caller (otherwise retain and document the ClusterIP dependency).

## Copy and validate before public DNS

Stop and fence only Docker Pocket ID. Recheck its `pocketid-data` mount and
wait out the Docker heartbeat (90 seconds); do not edit `francis_hosts`.
Copy the stopped volume root to the `pocket-id` claim as `1000:1000`. Compare
file counts, hashes and modes, including SQLite and its journals. Check
SQLite integrity on a private copy and verify encryption material is
provisioned without printing it. Use the [manual backup and restore proof](media-cutover.md#prove-the-real-state-backups)
on a separate claim and repeat parity before merging. Keep clients frozen.

With no public DNS change, install a temporary **client-local hostname
mapping** on each test device: LAN → `10.77.80.10`; off-LAN tailnet →
`10.77.80.11`. Keep the production hostname and TLS. After Flux applies the activation PR and its route, verify:

- Fresh passkey sign-in on both paths and fresh login through every retained
  OIDC caller (including discovery and token exchange from the actual workload).
- A second fresh passkey sign-in per path with forged `X-Forwarded-For:
  192.0.2.123` on the verification request. In the audit log the **LAN**
  source must be the LAN test client's address. The **userspace tailnet**
  source must be the router's cluster-side source (the `tailnet-router`
  Cilium endpoint's IPv4, not the off-LAN client's tailnet IP). Inspect
  `kubectl -n tailnet-router get ciliumendpoints -o json` privately, not the
  router pod. Stop if another translation is observed until the legitimate
  source is proved. Neither path may attribute to
  the forged value. Check refused clients too; HTTP success is not proxy proof.

On a clean Pocket ID tab before the second sign-in, use this console snippet
and confirm the test header in Network. Reload afterwards; never export the
request or replay a used assertion.

```javascript
const open = XMLHttpRequest.prototype.open;
XMLHttpRequest.prototype.open = function (method, url, ...args) {
  const result = open.call(this, method, url, ...args);
  const target = new URL(url, location.href);
  if (method.toUpperCase() === 'POST' && target.origin === location.origin &&
      target.pathname === '/api/webauthn/login/finish') {
    this.setRequestHeader('X-Forwarded-For', '192.0.2.123');
  }
  return result;
};
```

If either proxy test fails, stop; do not widen `TRUST_PROXY` to make it pass.
Check the first scheduled backup, then switch DNS as in the shared guide.
Remove the overrides and repeat sign-in. Retire old Docker OIDC
egress and its dedicated Traefik allow only after acceptance.

## Roll back

Follow the shared rollback order. After the cluster app is off, wait out
any remaining host heartbeat and reverse the caller policy before starting
Docker. Keep OIDC clients frozen until the Docker issuer is reachable again.

Reverse the exact caller change: restore any removed
Docker HTTPS egress and dedicated Traefik allow for the migrated callers;
remove the Immich `hostAliases` entry and Pocket ID TCP 1411 allow; replace the
three deny selectors with the original namespace `Exists` + `NotIn:
[tailnet-router]` selector. Revert any additional caller's recorded commit.
Start the original container with `docker start pocket-id`.
If it was lost, stop and confirm the named volume and bootstrap environment
are still original before an explicitly approved profile-only recovery:

```bash
docker compose --env-file /srv/init/.env -f /srv/init/compose.yml \
  --profile pocket-id-rollback up -d --no-deps pocket-id
```

Never bring up all of `init` for this rollback. After Docker health, restore DNS on both planes. Use an
existing passkey and retest every retained OIDC client; restore the saved
restart policy and keep the bootstrap hold until the old writer is the
approved steady state. New passkeys, users, OIDC changes and sign-in history
are lost on returning to the untouched volume; renew sessions as needed.
