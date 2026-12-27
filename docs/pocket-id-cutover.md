# Pocket ID cutover

Move last of the small apps, alone. Keep independent administrative access
throughout, and move or retire Docker Portainer, Beszel and Immich as OIDC
callers (or prove replacement login). Docker cannot reach the new gateway.
Inventory all remaining clients; keep the issuer, origin, passkeys and keys.

Use the [shared preflight, fencing and copy procedures](small-apps-cutover.md#preflight-and-fences)
with `app=pocket-id`. The cluster Deployment must start at zero. An empty
instance can permit first-visitor setup; do not scale up before live-data
parity and off-site proof or the confirmed-cap local restore. In that case the
move is provisional and the child Kustomization stays suspended, with no
scheduled source until off-site proof passes.

## Fence Docker bootstrap and prepare callers

Pocket ID is in `docker/init/compose.yml`, not Portainer. Record and pause
all `docker-host` Ansible runs. Its bootstrap task copies this file to
`/srv/init` and runs Compose `present` with `remove_orphans`; its verify task
iterates `docker_bootstrap_containers` and requires Pocket ID running and
healthy. **Do not run that play to install the fence.** Keep it blocked for
rollback retention unless a reviewed role change makes both the Compose
profile and the verification inventory agree. Ignoring the verify failure
would not prevent earlier reconciliation of `init`.

Merge `profiles: [pocket-id-rollback]` on the service (keep its Host rule and
volume). Install only the reviewed, non-secret Compose file atomically, not
`.env`, and do not run Compose `up`. Run after the shared shell setup and
before this guide's single Docker stop. Check both profiles without dumping config:

```bash
ssh -T "$DOCKER_SSH" 'sudo -n bash -ec '\''
  cd /srv/init
  tmp=$(mktemp .compose-cutover.XXXXXXXX)
  trap "rm -f -- \"\$tmp\"" EXIT
  cat > "$tmp"
  inactive=$(docker compose --env-file .env -f "$tmp" config --services)
  active=$(docker compose --env-file .env -f "$tmp" --profile pocket-id-rollback config --services)
  if grep -Fxq pocket-id <<< "$inactive"; then exit 1; fi
  grep -Fxq pocket-id <<< "$active"
  chmod 0755 "$tmp"; mv -f -- "$tmp" compose.yml
'\''' < docker/init/compose.yml
installed=$(d sha256sum /srv/init/compose.yml | awk '{print $1}')
reviewed=$(shasum -a 256 < docker/init/compose.yml | awk '{print $1}')
test "$installed" = "$reviewed"
```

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

Run the shared `close_cluster` and `fence_sources`, and load `stop_docker`.
After the bootstrap fence above, run `stop_docker pocket-id` **once**. Do not
run the Portainer stop invocation or stop the `init` stack.
Recheck the stopped container and its `pocketid-data` mount before starting
Kubernetes. Wait out any host heartbeat (90 seconds); do not edit
`francis_hosts`. Run `copy_state pocketid-data pocket-id .`, `proof pocket-id`,
`check_proof pocket-id .` and the shared SQLite check before `finish_proof pocket-id`.
Verify the existing encryption material was provisioned without reading it
into output. Set `controllers.app.replicas: 1` in Git and resume/start using
the shared steps; keep clients frozen.

With no public DNS change, install a temporary **client-local hostname
mapping** on each test device: LAN → `10.77.80.10`; off-LAN tailnet →
`10.77.80.11`. Keep the production hostname and TLS. Remove overrides after
testing. Restore the route only after the local smoke test and verify:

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
Only after these tests switch the router mapping and public record per the
[shared DNS procedure](small-apps-cutover.md#start-validate-then-switch-dns).
Repeat sign-in without the client-local overrides. Retire old Docker OIDC
egress and its dedicated Traefik allow only after acceptance.

## Roll back

Follow the [shared abort or rollback sequence](small-apps-cutover.md#abort-or-roll-back)
through the cluster stop, backup fencing, rescue and proof-marker removal. Keep
Pocket ID at zero in Git. Do not run the shared Docker restart or automation
steps. Wait out any remaining host heartbeat, then reverse the caller policy and
DNS below before starting Docker.

Reverse the exact caller change: restore any removed
Docker HTTPS egress and dedicated Traefik allow for the migrated callers;
remove the Immich `hostAliases` entry and Pocket ID TCP 1411 allow; replace the
three deny selectors with the original namespace `Exists` + `NotIn:
[tailnet-router]` selector. Revert any additional caller's recorded commit.
Restore Docker DNS for Pocket ID on both planes. Require the intended policy
and resolver state before testing original OIDC flows.

Use `start_retained pocket-id` for the original Docker container.
If it was lost, stop and confirm the named volume and bootstrap environment
are still original before an explicitly approved profile-only recovery:

```bash
d docker compose --env-file /srv/init/.env -f /srv/init/compose.yml \
  --profile pocket-id-rollback up -d --no-deps pocket-id
```

Never bring up all of `init` for this rollback. After Docker health, use an
existing passkey and retest every retained OIDC client; restore the saved
restart policy and keep the bootstrap hold until the old writer is the
approved steady state. New passkeys, users, OIDC changes and sign-in history
are lost on returning to the untouched volume; renew sessions as needed.
