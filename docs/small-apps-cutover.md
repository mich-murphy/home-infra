# Small app cutovers

Move Miniflux, Audiobookshelf, CouchDB and Pinchflat one at a time from VM 102.
Read the app's steps first. [Pocket ID](pocket-id-cutover.md) uses the shared
procedure in its own window.

## Preflight and fences

- Require tailnet-router Ready and passing LAN and off-LAN
  [connectivity checks](runbooks/gateways.md#check-who-can-reach-what), not the
  example route creation. Enroll via [Tailscale](https://login.tailscale.com/admin/machines)
  if needed. Verify pins, claims, space and [B2 caps](truenas-storage.md#backblaze-caps)
  (1.7 GB once exhausted the download cap).
- Record Docker access, callers and both DNS answers (A/AAAA/CNAME and TTL).
  Docker cannot reach the gateways. Freeze clients and jobs until acceptance.
  Use supported kubectl, Bash and private scratch, without tracing.

```bash
set -euo pipefail
umask 077
export KUBECONFIG="$HOME/.config/home-infra/cluster/kubeconfig"
read -rs -p 'Docker SSH destination: ' DOCKER_SSH; printf '\n'
read -r -p 'App: ' app
case "$app" in
  miniflux) deploy=miniflux-app; uid=999; claims=(miniflux) ;;
  audiobookshelf) deploy=$app; uid=0; claims=(audiobookshelf-config audiobookshelf-metadata) ;;
  couchdb) deploy=$app; uid=5984; claims=(couchdb) ;;
  pinchflat) deploy=$app; uid=1215; claims=(pinchflat) ;;
  pocket-id) deploy=$app; uid=1000; claims=(pocket-id) ;;
  *) exit 1 ;;
esac
k() { kubectl -n "$app" "$@"; }
f() { kubectl -n flux-system "$@"; }
d() { ssh -n "$DOCKER_SSH" "sudo -n $*"; }
if [[ -z ${work:-} ]]; then
  work=$(mktemp -d)
  printf '%s\n' "$app" > "$work/app"
fi
test "$(<"$work/app")" = "$app"
manager=cutover-window
k wait --for=condition=Ready externalsecret --all --timeout=120s
```

Set `$work` to the same private path before running setup again, but only to
continue the same window while the original Docker writer has not been restarted
after the copy, or to finish that window's deferred proof. Once rollback returns
service to Docker, archive `$work` and use a new directory for any later move:
take a fresh Docker copy or dump and repeat parity. If the scheduled sources are
still absent, carry forward only their saved specs and the PVC UID records, after
verifying the live claims still match. Never reuse proof markers, dumps or
snapshots from the old window. Resolve retained `cutover-cold-*` snapshot names
before a new local proof.

Freeze changes to these Flux objects, including the child's Git suspend field,
until the hold is released. Load the functions before running the fence commands.
Call each function on its own line, never inside `if`, `&&` or `||`: Bash ignores
`set -e` there.

```bash
flux_request() {
  local cli=$1 obj=$2 token
  token=$(uuidgen)
  "$cli" annotate "$obj" "reconcile.fluxcd.io/requestedAt=$token" --overwrite --field-manager="$manager" >/dev/null || return 1
  "$cli" wait --for="jsonpath={.status.lastHandledReconcileAt}=$token" "$obj" --timeout=10m >/dev/null
}
held() { "$1" get "$2" -o json | jq -e '.spec.suspend == true' >/dev/null; }
set_suspend() {
  "$1" patch "$2" --type=merge --field-manager="$manager" -p "{\"spec\":{\"suspend\":$3}}" >/dev/null || return 1
  flux_request "$1" "$2" || return 1
  "$1" get "$2" -o json | jq -e --argjson want "$3" '(.spec.suspend // false) == ($want // false)' >/dev/null
}
ready_at() {
  f get kustomization "$1" -o json | jq -e --arg rev "$2" '
    .spec.suspend != true and .status.observedGeneration == .metadata.generation and .status.lastAppliedRevision == $rev and
    any(.status.conditions[]; .type=="Ready" and .status=="True")' >/dev/null
}
root_ok() {
  local rev
  rev=$(f get gitrepository flux-system -o json | jq -er '.status.artifact.revision | select(length > 0)') || return
  ready_at flux-system "$rev" || return
  printf '%s\n' "$rev"
}
hold_flux() {
  local before after
  before=$(root_ok)
  set_suspend f "kustomization/$app" true
  flux_request f kustomization/flux-system
  after=$(root_ok)
  test "$before" = "$after"
  held f "kustomization/$app"
  set_suspend k "hr/$app" true
}
stop_k() {
  k scale "deploy/$1" --replicas=0
  k wait --for=delete pod -l "app.kubernetes.io/controller=$2" --timeout=180s
  k_off "$@"
}
k_off() {
  k get "deploy/$1" -o json | jq -e '.spec.replicas == 0' >/dev/null || return 1
  k get pod -l "app.kubernetes.io/controller=$2" -o json | jq -e '.items | length == 0' >/dev/null
}
ready_k() {
  k rollout status "deploy/$1" --timeout=180s || return 1
  k get "deploy/$1" -o json | jq -e '.status.observedGeneration == .metadata.generation and
    .spec.replicas == 1 and .status.readyReplicas == 1 and .status.updatedReplicas == 1' >/dev/null
}
close_cluster() {
  hold_flux
  k delete httproute "$app" "$app-redirect" --ignore-not-found --wait=true
  stop_k "$deploy" app
}
```

Run `close_cluster` before fencing backups.

Require parent Ready at the same current revision, not just a token. If it
strips the hold, use a Git-owned suspension. [Flux cleanup][kc] can strip
ordinary patches; [Helm drift][hc] can undo scales.

**Fence backups before writes.** Save each scheduled source's spec and UID;
foreground deletion removes its cache and mover dependents, not the app PVC
or B2 repository. Wait away from cron until idle; never force deletion. These
are dedicated namespaces: require no source, destination, Job or mover pod
before any write or retry. Record and recheck each bound app PVC UID.

```bash
claim_uid() {
  k get pvc "$1" -o json | jq -er '
    select(.status.phase=="Bound" and .metadata.deletionTimestamp==null and
      all(.metadata.ownerReferences[]?; .kind!="ReplicationSource")) | .metadata.uid'
}
same_claims() {
  local claim now
  for claim in "${claims[@]}"; do
    now=$(claim_uid "$claim") || return 1
    test -s "$work/$claim.pvc-uid" || return 1
    test "$now" = "$(<"$work/$claim.pvc-uid")" || return 1
  done
}
no_movers() {
  k get jobs -o json | jq -e '.items | length == 0' >/dev/null || return 1
  k get pods -o json | jq -e 'all(.items[];
    .metadata.labels["app.kubernetes.io/created-by"] != "volsync" and
    all(.metadata.ownerReferences[]?; .kind != "Job"))' >/dev/null
}
no_sources() {
  held f "kustomization/$app" || return 1
  k get replicationsources,replicationdestinations -o json |
    jq -e '.items | length == 0' >/dev/null || return 1
  no_movers || return 1
  same_claims
}
fence_sources() {
  local claim source pvc
  held f "kustomization/$app"
  no_movers
  for claim in "${claims[@]}"; do
    pvc=$(claim_uid "$claim")
    if [[ ! -e $work/$claim.pvc-uid ]]; then printf '%s\n' "$pvc" > "$work/$claim.pvc-uid"; fi
    source=$(k get replicationsource "$claim" --ignore-not-found -o json)
    if [[ -z $source ]]; then test -s "$work/$claim.source"; continue; fi
    jq -e 'any(.status.conditions[]; .type=="Synchronizing" and
      .status=="False" and .reason=="WaitingForSchedule")' <<< "$source" >/dev/null
    jq -er '.metadata.uid' <<< "$source" >> "$work/$claim.source-uids"
    if [[ ! -e $work/$claim.source ]]; then
      jq -e 'select(.spec.trigger.schedule != null) |
        {apiVersion,kind,metadata:{name:.metadata.name,namespace:.metadata.namespace},spec}' \
        <<< "$source" > "$work/$claim.source.pending"
      mv "$work/$claim.source.pending" "$work/$claim.source"
    fi
  done
  same_claims
  no_movers
  k delete replicationsource "${claims[@]}" --ignore-not-found --cascade=foreground --wait=true --timeout=10m
  no_sources
}
```

Run `fence_sources` before copying. On retry clean up any proof objects first
with `finish_proof <claim>`; use `no_sources` to verify the namespace is idle.

For Portainer, record and disable polling and the deploy webhook; block manual
redeploy and verify none is queued or running. Pocket ID uses its bootstrap
fence. Retain original stacks, containers, layers and volumes.

```bash
docker_stopped() {
  local state
  state=$(d docker inspect --format "'{{.State.Running}} {{.State.ExitCode}} {{.HostConfig.RestartPolicy.Name}}'" "$1")
  test "$state" = 'false 0 no'
}
stop_docker() {
  local policy running
  if [[ ! -e $work/$1.restart ]]; then
    policy=$(d docker inspect --format "'{{with .HostConfig.RestartPolicy}}{{.Name}}{{if and (eq .Name \"on-failure\") (gt .MaximumRetryCount 0)}}:{{.MaximumRetryCount}}{{end}}{{end}}'" "$1")
    test -n "$policy"
    (set -o noclobber; printf '%s\n' "$policy" > "$work/$1.restart")
  fi
  test -s "$work/$1.restart"
  running=$(d docker inspect --format "'{{.State.Running}}'" "$1")
  case "$running" in true|false) ;; *) return 1 ;; esac
  d docker update --restart=no "$1" >/dev/null
  if [[ $running == true ]]; then d docker stop --time 120 "$1" >/dev/null; fi
  docker_stopped "$1"
}
```

For the four Portainer apps run `stop_docker "$app"` once after fencing the
stack. Pocket ID runs its own single invocation after installing its profile.
An API/SSH error or unclean stop blocks the move. Leave Docker's Miniflux DB
up only for the stopped-app dump.

## Cold copy

Verify mounts and rehearse the helper on a disposable PVC. Clear only the
cluster rehearsal copy. Keep cold files with their journals; reject unsupported
special files, ACLs or xattrs. Never chown NFS.

| App | Docker volume | Claim | Path in claim | Ownership |
| --- | --- | --- | --- | --- |
| Audiobookshelf | `audiobookshelf-data` | `audiobookshelf-config` | `.` | 0:0 |
| Audiobookshelf | `audiobookshelf-metadata` | `audiobookshelf-metadata` | `.` | 0:0 |
| CouchDB | `couchdb-data` | `couchdb` | `data` | 5984:5984 |
| Pinchflat | `pinchflat-data` | `pinchflat` | `.` | normalize to 1215:1215 |
| Pocket ID | `pocketid-data` | `pocket-id` | `.` | 1000:1000 |

```bash
helper() {
  jq -n --arg app "$app" --arg claim "$1" --argjson uid "$uid" '
    {apiVersion:"v1",kind:"Pod",metadata:{name:"cutover-helper",namespace:$app},
     spec:{restartPolicy:"Never",automountServiceAccountToken:false,
       securityContext:({runAsNonRoot:($uid != 0),runAsUser:$uid,runAsGroup:$uid,
         seccompProfile:{type:"RuntimeDefault"}} +
         (if $uid == 0 then {} else {fsGroup:$uid,fsGroupChangePolicy:"OnRootMismatch"} end)),
       containers:[{name:"shell",
         image:"docker.io/library/postgres:19@sha256:f8f9045d6c44914ba11f543c384de341695e210d2af440c6b82a409de20a80c6",
         command:["sleep","86400"],securityContext:{allowPrivilegeEscalation:false,
           capabilities:{drop:["ALL"]}},resources:{requests:{cpu:"10m",memory:"64Mi"},limits:{memory:"384Mi"}},
         volumeMounts:[{name:"state",mountPath:"/restore"}]}],
       volumes:[{name:"state",persistentVolumeClaim:{claimName:$claim}}]}}' | k create -f -
  k wait --for=condition=Ready pod/cutover-helper --timeout=180s
}
inside() { k exec pod/cutover-helper -- "$@"; }
remove_helper() { k delete pod/cutover-helper --wait=true; }
tree='cd "$1"; export LC_ALL=C
  regular=$(find . -path ./lost+found -prune -o -type f -printf . -quit); test -n "$regular"
  special=$(find . -path ./lost+found -prune -o ! -type f ! -type d ! -type l -printf . -quit); test -z "$special"
  find . -path ./lost+found -prune -o ! -path . -printf "%P\t%y\t%m\t%l\0" | sort -z | sha256sum
  find . -path ./lost+found -prune -o -type f -print0 | sort -z | xargs -0r sha256sum --zero | sha256sum'
owner_mode() {
  inside bash -ec '
    cd "$1"; test -w . && test -x . || exit 1
    root=$(stat -c "%u:%g" .); test "$root" = "$2:$2" || test "$root" = "0:$2" || exit 1
    wrong=$(find . -path ./lost+found -prune -o ! -path . \( ! -uid "$2" -o ! -gid "$2" \) -printf . -quit)
    test -z "$wrong"
  ' bash "$1" "$uid"
}
begin_write() {
  no_sources
  held k "hr/$app"
  k_off "$deploy" app
  rm -f "$work/offsite-ok" "$work/local-ok" "$work/activation-ok"
  touch "$work/target-written"
}
copy_state() {
  local src="/var/lib/docker/volumes/$1/_data" claim=$2 target="/restore/$3"
  docker_stopped "$app"
  d "bash -euo pipefail -c '$tree' bash '$src'" > "$work/$claim.tree"
  begin_write
  helper "$claim"
  inside bash -ec 'mkdir -p "$1"; test -w "$1";
    find "$1" -mindepth 1 -maxdepth 1 ! -name lost+found -exec rm -rf -- {} +' bash "$target"
  d "bash -euo pipefail -c 'cd \"\$1\"; find . -mindepth 1 -maxdepth 1 ! -name lost+found -print0 | tar --null -T - -cpf -' bash '$src'" |
    k exec -i pod/cutover-helper -- tar --no-same-owner --no-overwrite-dir -C "$target" -xpf -
  inside find "$target" -mindepth 1 -path "$target/lost+found" -prune -o -type d -perm -2000 -exec chmod g-s {} +
  inside bash -euo pipefail -c "$tree" bash "$target" > "$work/$claim.target"
  cmp -s "$work/$claim.tree" "$work/$claim.target"
  owner_mode "$target"
  remove_helper
}
```

## Exact off-site proof

Only after **all** the app's claims pass cold parity, create a fresh manual-only
source for each claim. `last: unlimited` prevents the test forgetting prior
B2 points. Require matching Restic **short IDs** from `snapshot … saved` and
`restoring snapshot …` in [mover status][log], plus the checks below. Missing
or mismatched IDs fail; `restoreAsOf` alone is not proof.

```bash
proof() {
  local claim=$1 input=${2:-$1} source="cutover-$1" run snap saved restored size
  size=$(claim_size "$claim")
  run=$(uuidgen)
  no_sources
  jq --arg name "$source" --arg run "$run" --arg input "$input" '
    .metadata.name=$name | .spec.sourcePVC=$input | .spec.trigger={manual:$run} |
    .spec.restic.retain={last:"unlimited"}' "$work/$claim.source" | k create -f -
  k get "replicationsource/$source" -o json | jq -er '.metadata.uid' >> "$work/$claim.source-uids"
  k wait --for="jsonpath={.status.lastManualSync}=$run" "replicationsource/$source" --timeout=20m
  k get "replicationsource/$source" -o json | jq '{status}' > "$work/$claim.backup-result"
  snap=$(jq -er '.status.lastSyncTime' "$work/$claim.backup-result")
  saved=$(jq -er '.status.latestMoverStatus.logs | capture("(?m)^snapshot (?<id>[0-9a-f]{8}) saved$").id' \
    "$work/$claim.backup-result")
  jq --arg run "$run" --arg snap "$snap" --arg size "$size" '
    {apiVersion,kind:"ReplicationDestination",metadata:{name:"cutover-proof",namespace:.metadata.namespace},
     spec:{trigger:{manual:$run},restic:(.spec.restic | del(.retain,.pruneIntervalDays) +
       {restoreAsOf:$snap,capacity:$size,accessModes:["ReadWriteOnce"]})}}' "$work/$claim.source" | k create -f -
  k wait --for="jsonpath={.status.lastManualSync}=$run" replicationdestination/cutover-proof --timeout=20m
  restored=$(k get replicationdestination cutover-proof -o json | jq -er '
    .status.latestMoverStatus.logs | capture("(?im)^restoring snapshot (?<id>[0-9a-f]{8}) ").id')
  test "$saved" = "$restored"
  printf '%s %s\n' "$saved" "$restored" > "$work/$claim.restic-ids"
  k wait --for='jsonpath={.status.latestImage.kind}=VolumeSnapshot' replicationdestination/cutover-proof --timeout=120s
  mount_proof "$claim" volsync.backube ReplicationDestination cutover-proof
}
claim_size() { k get pvc "$1" -o jsonpath='{.spec.resources.requests.storage}'; }
restore_pvc() {
  local size
  size=$(claim_size "$1")
  jq -n --arg size "$size" --arg group "$2" --arg kind "$3" --arg name "$4" --arg pvc "$5" '
    {apiVersion:"v1",kind:"PersistentVolumeClaim",metadata:{name:$pvc},
     spec:{storageClassName:"app-lvm",accessModes:["ReadWriteOnce"],resources:{requests:{storage:$size}},
      dataSourceRef:{apiGroup:$group,kind:$kind,name:$name}}}' | k create -f -
  k wait --for='jsonpath={.status.phase}=Bound' "pvc/$5" --timeout=180s
}
mount_proof() { restore_pvc "$@" cutover-proof; helper cutover-proof; }
check_proof() {
  owner_mode "/restore/$2"
  inside bash -euo pipefail -c "$tree" bash "/restore/$2" > "$work/$1.proof-tree"
  cmp -s "$work/$1.tree" "$work/$1.proof-tree"
}
finish_proof() {
  k delete pod cutover-helper --ignore-not-found --wait=true
  k delete pvc cutover-proof --ignore-not-found --wait=true
  k delete replicationdestination cutover-proof --ignore-not-found --cascade=foreground --wait=true
  k delete replicationsource "cutover-$1" --ignore-not-found --cascade=foreground --wait=true
  no_sources
}
```

For SQLite apps, before cleanup export the proof tree privately to local scratch
and run `sqlite3 -readonly "$db" 'PRAGMA integrity_check;'` there with its
matching WAL (set `$db` to each private app DB). Require `ok`, and test each
DB parent in the helper with `inside test -w "$parent"` and `inside test -x "$parent"`. Do not log file names. For
Miniflux run its Postgres proof below instead. Only then `finish_proof <claim>`.

After all B2 restores pass, run `touch "$work/offsite-ok"`. If Backblaze
confirms the daily cap, cancel any failed proof with `finish_proof <claim>`.
Verify a local snapshot restore of **every** claim with the same content/DB
checks; mark `touch "$work/local-ok"` and keep Docker, snapshots and `$work`.
The move can go live **provisionally**; keep its app Kustomization suspended
and scheduled sources absent. Do not waive other failures.

```bash
local_proof() {
  local claim=$1 snap="cutover-cold-$1"
  no_sources
  jq -n --arg snap "$snap" --arg claim "$claim" '
    {apiVersion:"snapshot.storage.k8s.io/v1",kind:"VolumeSnapshot",metadata:{name:$snap},
     spec:{volumeSnapshotClassName:"app-lvm",source:{persistentVolumeClaimName:$claim}}}' | k create -f -
  k wait --for='jsonpath={.status.readyToUse}=true' "volumesnapshot/$snap" --timeout=180s
  mount_proof "$claim" snapshot.storage.k8s.io VolumeSnapshot "$snap"
}
```

After reset, load every function block in this guide, confirm `no_sources` still
passes, then use
`restore_pvc "$claim" snapshot.storage.k8s.io VolumeSnapshot "cutover-cold-$claim" cutover-cold-data`
and `proof "$claim" cutover-cold-data` for each claim. Repeat the checks and
`finish_proof "$claim"`, then delete the scratch `cutover-cold-data` PVC. Once
all off-site restores pass, mark `offsite-ok` and restore schedules below.

## Start, validate, then switch DNS

Put durable value changes (Audiobookshelf writable mount; Pocket ID one
replica) in Git before lifting the child hold. Apply the same values to the
HelmRelease for the window while the child is suspended. Recheck the stopped
Docker app (also Docker DB for Miniflux) and no schedule. Explicitly set the
Helm app controller to one (and Miniflux `db` to one) and resume the release.

```bash
no_sources
test -e "$work/offsite-ok" || test -e "$work/local-ok" || exit 1
docker_stopped "$app"
values='{"app":{"replicas":1}}'
if [[ $app == miniflux ]]; then
  docker_stopped miniflux-db
  values='{"app":{"replicas":1},"db":{"replicas":1}}'
fi
k patch "hr/$app" --type=merge --field-manager="$manager" -p "{\"spec\":{\"values\":{\"controllers\":$values}}}"
set_suspend k "hr/$app" null
ready_k "$deploy"
if [[ $app == miniflux ]]; then ready_k miniflux-db; fi
k get "hr/$app" -o json | jq -e '
  .status.observedGeneration == .metadata.generation and
  any(.status.conditions[]; .type=="Ready" and .status=="True")' >/dev/null
```

With routes still absent, use a local port-forward for a private smoke test
(`kubectl -n "$app" port-forward "deploy/$deploy" 18080:APP_PORT --address=127.0.0.1`,
using 8080, 80, 5984, 8945 or 1411 respectively). Check that the reply identifies
this app, not just its status code: another forward on the same port can answer
instead. Stop the forward afterwards. Restore routes with
`k create -f "kubernetes/apps/$app/route.yaml"`; require both routes' current
`Accepted`/`ResolvedRefs` and the HelmRelease's current Ready generation.
Now TLS-test with `curl --resolve` or a temporary hosts override on an allowed
client. **Accepted routes are reachable before DNS moves.** Keep normal
clients frozen; perform real-function and allowed/refused tests before DNS.
Test pod denial against the Gateway Service ClusterIP as well, so a Talos
timeout isn't mistaken for Cilium denial.

After the separate RouterOS DNS filter has landed, add just the app's
`routeros_gateway_apps` entry, run the [RouterOS play](ansible.md#run-a-play)
with `--limit routeros`, and create the exact DNS-only public A in the
[provider](https://dash.cloudflare.com/). Preserve the wildcard and Docker
Host rules/list entries; CI still compares them exactly. Reverse only this
app's entry and its recorded public override on rollback.

| Host under `local.elmurphy.com` | Router key | Router A | Public A |
| --- | --- | --- | --- |
| `miniflux`, `audiobookshelf`, `couchdb`, `pocket-id` | `home_lan` | 10.77.80.10 | 10.77.80.11 |
| `pinchflat` | `admin` | 10.77.80.30 | 10.77.80.30 |

Verify exact answers and access using real DNS. `home` allows main Wi-Fi;
`admin` allows MGMT. Off-LAN use an eligible tailnet client; test wrong
networks/gateway, guest, KDS, SRV, ungranted tailnet and WAN without Tailscale
for denial. After parity and functional activation pass, record
`touch "$work/activation-ok"`. Reopen clients on acceptance, or provisionally
on the confirmed-cap path if `no_sources` still passes. **Run
`restore_schedules` only after off-site proof** (or on the unchanged-target abort below).
A recreated source starts an initial sync immediately, before its cron tick.
If `restore_schedules` fails, the hold may already be lifted: run `hold_flux`,
then `fence_sources` once any running sync is idle, before investigating.

```bash
restore_schedules() {
  local claim rev
  no_sources || return 1
  if [[ -e $work/target-written ]]; then
    test -e "$work/offsite-ok" && test -e "$work/activation-ok" || return 1
    docker_stopped "$app" || return 1
    ready_k "$deploy" || return 1
    if [[ $app == miniflux ]]; then
      docker_stopped miniflux-db || return 1
      ready_k miniflux-db || return 1
    fi
  else
    held k "hr/$app" || return 1
    k_off "$deploy" app || return 1
  fi
  rev=$(root_ok) || return 1
  set_suspend f "kustomization/$app" null || return 1
  ready_at "$app" "$rev" || return 1
  same_claims || return 1
  for claim in "${claims[@]}"; do
    k get replicationsource "$claim" -o json | jq -Se '.spec | select(.trigger.schedule != null)' > "$work/$claim.restored-spec" || return 1
    jq -S '.spec' "$work/$claim.source" > "$work/$claim.original-spec" || return 1
    cmp -s "$work/$claim.original-spec" "$work/$claim.restored-spec" || return 1
  done
  if [[ -e $work/activation-ok ]]; then
    ready_k "$deploy" || return 1
    if [[ $app == miniflux ]]; then ready_k miniflux-db || return 1; fi
  fi
}
```

Git doesn't set `replicas` for these apps, except Pocket ID. Once
`restore_schedules` passes, remove the override that the start step left on the
HelmRelease:

```bash
if [[ $app != pocket-id ]]; then
  values='{"app":{"replicas":null}}'
  if [[ $app == miniflux ]]; then values='{"app":{"replicas":null},"db":{"replicas":null}}'; fi
  k patch "hr/$app" --type=merge --field-manager="$manager" -p "{\"spec\":{\"values\":{\"controllers\":$values}}}"
  gen=$(k get "hr/$app" -o jsonpath='{.metadata.generation}')
  k wait --for="jsonpath={.status.observedGeneration}=$gen" "hr/$app" --timeout=300s
  k wait --for=condition=Ready "hr/$app" --timeout=300s
  ready_k "$deploy"
fi
```

## App-specific steps

### Miniflux

Replace the rehearsal DB with a fresh stopped-app dump and check logical
parity. Keep Docker's original archive; no private SQL file or DB `timeout`.

```bash
no_sources
docker_stopped miniflux
pg='sh -ec '\''exec "$0" -U "$POSTGRES_USER" "$@"'\'''
cat > "$work/parity.sql" <<'SQL'
SELECT c.relname, query_to_xml(format(
  'SELECT count(*) AS n, md5(string_agg(h, '''' ORDER BY h COLLATE "C")) AS hash FROM
   (SELECT md5(t::text) AS h FROM public.%I t) s', c.relname), false, true, '')
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname='public' AND c.relkind='r' ORDER BY c.relname;
SELECT sequencename, increment_by, min_value, max_value, cache_size, cycle,
  query_to_xml(format('SELECT last_value, is_called FROM public.%I', sequencename),false,true,'')
FROM pg_sequences WHERE schemaname='public' ORDER BY 1;
SELECT indexname, md5(indexdef) FROM pg_indexes WHERE schemaname='public' ORDER BY 1;
SELECT conrelid::regclass, conname, md5(pg_get_constraintdef(oid)) FROM pg_constraint
WHERE connamespace='public'::regnamespace ORDER BY 1,2;
SELECT extname, extversion FROM pg_extension ORDER BY 1;
SELECT current_setting('server_version'), datlocprovider, datcollate, datctype,
  datlocale, daticurules, datcollversion, pg_encoding_to_char(encoding)
FROM pg_database WHERE datname=current_database();
SQL
printf -v sql '%q' "$(<"$work/parity.sql")"
if [[ ! -e $work/docker-miniflux-original.dump ]]; then
  d "docker exec miniflux-db $pg pg_dump -Fc -d miniflux" > "$work/docker-miniflux-original.pending"
  d "docker exec miniflux-db $pg psql -XAt -v ON_ERROR_STOP=1 -d miniflux -c $sql" > "$work/pg.source"
  mv "$work/docker-miniflux-original.pending" "$work/docker-miniflux-original.dump"
fi
stop_docker miniflux-db
begin_write
k scale deploy/miniflux-db --replicas=1
k rollout status deploy/miniflux-db --timeout=180s
k exec deploy/miniflux-db -c app -- sh -ec '
  dropdb -U "$POSTGRES_USER" --if-exists --force "$POSTGRES_DB"
  createdb -U "$POSTGRES_USER" --template=template0 "$POSTGRES_DB"'
k exec -i deploy/miniflux-db -c app -- sh -ec '
  exec pg_restore -U "$POSTGRES_USER" --exit-on-error --single-transaction --no-owner -d "$POSTGRES_DB"' < "$work/docker-miniflux-original.dump"
k exec -i deploy/miniflux-db -c app -- sh -ec '
  exec psql -XAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' \
  < "$work/parity.sql" > "$work/pg.target"
cmp -s "$work/pg.source" "$work/pg.target"
stop_k miniflux-db db
```

With the database stopped, run `proof miniflux` (or the cap-only local proof).
Before deleting the proof volume, check logical parity and `pg_amcheck`:

```bash
owner_mode /restore
pguser=$(k get deploy/miniflux-db -o json | jq -er '.spec.template.spec.containers[].env[] | select(.name=="POSTGRES_USER") | .value')
inside bash -ec '
  data="/restore/${PGDATA#/var/lib/postgresql/}"
  test -w "$data" && test -x "$data" && test "$(stat -c %u:%g "$data")" = 999:999 || exit 1
  pg_ctl -D "$data" -l /tmp/proof-postgres -o "-c listen_addresses= -c unix_socket_directories=/tmp" -w start
  psql -h /tmp -XAt -v ON_ERROR_STOP=1 -U "$1" -d miniflux -c "$2" > /tmp/parity
  pg_amcheck -h /tmp -U "$1" --install-missing -d miniflux >&2
  pg_ctl -D "$data" -m fast -w stop
' bash "$pguser" "$(<"$work/parity.sql")" > "$work/pg.recovery" 2>&1
inside cat /tmp/parity > "$work/pg.proof"
cmp -s "$work/pg.target" "$work/pg.proof"
finish_proof miniflux
```

Browser sign-in, then refresh feeds **5, 32, 38 and 40** once and confirm
successful fetch/parse. In the Google Reader client, authenticate, list
subscriptions and change/read back a test entry's read state. Wallabag was
already unavailable. Rollback loses cluster entries, read/star state and settings.

### Audiobookshelf

**Before** the outage, restore an audiobook sample from the encrypted B2
copy using the [recovery kit](runbooks/recovery-kit.md#restore-files-from-backblaze)
and compare its hash. The kit restores bytes, not permissions; verify those
separately. Snapshot the NAS dataset after stopping Docker.

If a confirmed daily cap deferred the B2 sample, restore the same sample from
the NAS snapshot to private scratch and compare its hash before provisional
activation. After reset, repeat the B2 sample restore; do not mark `offsite-ok`
or restore the schedules until it and both claim restores pass.

Copy both components from that one stop, then prove both with `proof` and
`check_proof <claim> .`, including SQLite checks before cleanup. Keep
`/data/audiobooks`, root 0:0 and port 80. On activation set `readOnly: false`
in Git and, with the child suspended, on the HelmRelease:

```bash
k patch hr/audiobookshelf --type=merge --field-manager="$manager" \
  -p '{"spec":{"values":{"persistence":{"audiobooks":{"globalMounts":[{"path":"/data/audiobooks","readOnly":false}]}}}}}'
```

Verify the NAS mount is the same export and writable by the app. Sign in,
play, seek and reconnect to check saved progress. Rollback loses progress
and library or settings changes; reconcile NAS changes separately.

### CouchDB

Record UUID equality privately on the old and new `GET /`. Use
`copy_state couchdb-data couchdb data`, then `proof couchdb`,
`check_proof couchdb data` and `finish_proof couchdb`. Copy the entire
713 MiB tree, not selected shards. Compare database/document counts and
checkpoints; sync a real Obsidian change both ways. Test CORS from
`app://obsidian.md`, `capacitor://localhost` and `http://localhost`: expect
204 rather than 200, requested allowed headers, `Vary: Origin` and possibly
extra exposed headers. An unknown origin must not get a usable allowance.
Pause sync on rollback; keep the stopped Docker container because its
layer holds the UUID. New documents, revisions and checkpoints are lost.

### Pinchflat

Never start restored state beside Docker. Record and turn off **Download
Media**, stop manual triggers, and drain jobs on Docker before stopping it.
That toggle does not fence queued retention deletes, quality-upgrade
redownloads, or forced downloads. Inspect the cold SQLite `oban_jobs` on a
private copy; require no executing, available, scheduled or retryable
retention, quality-upgrade or forced/download work before starting with the
live mount. If in doubt, drain on Docker and take a new cold copy. Stay outside the 01:00 and 02:00 UTC retention and quality-upgrade cron
windows; both workers can change files.

Use this query on the private cold database; require `0` before starting:

```bash
read -rs -p 'Private Pinchflat SQLite copy: ' db; printf '\n'
sqlite3 -readonly "$db" "SELECT count(*) FROM oban_jobs
 WHERE state IN ('executing','available','scheduled','retryable')
 AND (worker LIKE '%MediaRetentionWorker' OR worker LIKE '%MediaQualityUpgradeWorker'
      OR worker LIKE '%MediaDownloadWorker' OR worker LIKE '%DeletionWorker'
      OR worker LIKE '%FileSyncingWorker');" > "$work/pending"
test "$(<"$work/pending")" = 0
```

After Docker stops, take a **pre-write TrueNAS snapshot** of the shared
`media/youtube` subtree's dataset and verify selective recovery access.
Use `copy_state pinchflat-data pinchflat .`, then `proof pinchflat` and
`check_proof pinchflat .` and the SQLite check. Confirm both mounts face that subtree. Before allowing jobs, test writes:

```bash
k exec deploy/pinchflat -c app -- sh -ec '
  test "$(id -u)" = 1215
  p=$(mktemp /downloads/.cutover.XXXXXXXX)
  trap '\''rm -f -- "$p" "$p.moved"'\'' EXIT
  mv -- "$p" "$p.moved"; rm -- "$p.moved"'
```

Enable only a controlled one-item download; require
completion, playable output and correct file ownership. Restore recorded
settings on the accepted side. VolSync covers `/config` only. Rollback loses
cluster job/history changes and can leave **new, missing or overwritten**
NAS files; use selective snapshot recovery, not a dataset-wide revert.

## Abort or roll back

Freeze clients/jobs and run `close_cluster` before rescue or restarting
Docker. Restore its caller policy and both DNS answers; selectively reconcile
NAS writes before reopening. Choose the exit by state:

| When | Backup and data action | What stays closed |
| --- | --- | --- |
| **Before target writes** (`target-written` absent) | If no source deletion was attempted and the original scheduled sources are still present, leave them alone. If deletion began, require the saved PVC UID and source-spec records, verify the payload is unchanged, finish fencing with `fence_sources`, then use `restore_schedules` once Git keeps the app at zero. If the payload is uncertain, fence the sources before taking the next exit. | Keep the cluster writer at zero and the HelmRelease held. Do not delete healthy scheduled sources just to undo an abort before fencing. |
| **After writes, before acceptance** | Cancel any proof with `finish_proof <claim>` and verify `no_sources`. If activation passed (including provisional access), take the rescue below; otherwise keep failed data only for diagnosis. Restore Docker from retained volumes. | Keep child and HelmRelease held, backup sources absent and cluster routes closed. No normal backups until repaired and proved. |
| **After schedules were restored** | Re-fence with `fence_sources` before target repair or rescue. Save a cold cluster rescue after proving the writer is gone, then restore Docker as below. | Keep the child and HelmRelease held, sources absent and routes closed until a deliberate retry. |

On any exit, keep app replicas at zero in Git before lifting a cluster hold.
Do not resume production in a cleanup trap. For a valid cold file rescue use
`helper <claim>`, then `inside tar -C /restore --exclude=./lost+found -cpf - .`
to separate private archives (both Audiobookshelf claims from one stop), and
remove the helper. For Miniflux, never overwrite `docker-miniflux-original.dump`.
Only if `$work/activation-ok` exists (parity and activation passed) may a
stopped-app cluster dump be called `cluster-miniflux-rescue.dump`. If the DB
is up, use `k exec deploy/miniflux-db -c app -- sh -ec
'pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > "$work/cluster-miniflux-rescue.dump"`,
then `stop_k miniflux-db db`. If it is already off, use a cold PVC archive.
For incomplete replacements stop the DB; do not label any export a rescue.

After any rescue and before starting Docker, remove `"$work/activation-ok"`,
`"$work/offsite-ok"` and `"$work/local-ok"`. Keep `"$work/target-written"`, the
source specs, PVC UID records and any rescue. Do not finish a deferred proof or
restore cluster schedules from a rolled-back attempt.

Restart only Docker containers that were stopped. Use the existing originals;
Pocket ID has a separate profile fallback. For Miniflux require the Docker DB healthy before starting
the app (an early abort may have left it running):

```bash
start_retained() {
  local running
  running=$(d docker inspect --format "'{{.State.Running}}'" "$1")
  case "$running" in false) d docker start "$1" >/dev/null ;; true) ;; *) return 1 ;; esac
  d docker inspect --format "'{{.State.Health.Status}}'" "$1"
}
```

For Pocket ID, return to its [own rollback](pocket-id-cutover.md#roll-back)
before starting Docker. For Miniflux, run `start_retained miniflux-db` and wait
for healthy first. For the four Portainer apps, run `start_retained "$app"`, then
test the recorded Docker access matrix and function.
Once Docker passes and Kubernetes remains fenced, restore a saved policy with
`d docker update --restart="$(<"$work/$app.restart")" "$app"` (also for the
Miniflux DB if recorded), and restore original automation. No saved file means
that policy was not changed. Docker lacks post-copy writes; preserve any valid
rescue separately rather than merging divergent DB files.

[kc]: https://github.com/fluxcd/kustomize-controller/blob/v1.10.3/internal/controller/kustomization_controller.go
[hc]: https://github.com/fluxcd/helm-controller/blob/v1.7.3/internal/controller/helmrelease_controller.go
[log]: https://github.com/backube/volsync/blob/v0.17.0/internal/controller/mover/restic/logfilter.go
