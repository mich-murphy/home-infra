#!/usr/bin/env bash
set -euo pipefail
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

kube_version=$(<kubernetes/version)
installer=$(<talos/installer-image)
talosctl version --client --short | grep -Fx "Talos ${installer##*:}"
grep -Fq "/download/${installer##*:}/metal-amd64.iso" tofu/talos/main.tf
patches=()
for patch in talos/*.patch.yaml; do
  patches+=(--config-patch-control-plane "@$patch")
done
talosctl gen config talos-home https://10.77.20.20:6443 \
  --install-image "$installer" --kubernetes-version "$kube_version" \
  --additional-sans 127.0.0.1 --output-types controlplane \
  --output "$work/controlplane.yaml" "${patches[@]}"
talosctl validate -m metal --strict -c "$work/controlplane.yaml"

check-flux-kustomizations --self-test
check-flux-kustomizations
root=kubernetes/clusters/home
kustomize build "$root" > "$work/cluster.yaml"
yq -Ne 'select(.kind == "Kustomization") | .spec.path' "$work/cluster.yaml" > "$work/paths"
git ls-files 'kubernetes/**/kustomization.yaml' | while read -r file; do
  dir=${file%/*}
  [[ $dir == "$root" ]] && continue
  output="$work/standalone.yaml"
  if grep -Fxq "./$dir" "$work/paths"; then
    output="$work/cluster.yaml"
    [[ $dir == kubernetes/apps/* ]] && output="$work/apps.yaml"
    echo "./$dir" >> "$work/built"
  fi
  echo '---' >> "$output"
  kustomize build "$dir" >> "$output"
done
echo "./$root" >> "$work/built"
sort "$work/paths" > "$work/expected"
sort "$work/built" | diff -u "$work/expected" -

yq -o=json -I=0 '.' "$work/cluster.yaml" "$work/apps.yaml" | jq -ces '
  map(select(.kind == "HelmRepository" or .kind == "OCIRepository")) as $sources |
  .[] | select(.kind == "HelmRelease") |
  .metadata.namespace as $ns |
  (.spec.chartRef // .spec.chart.spec.sourceRef) as $ref |
  [$sources[] | select(.kind == $ref.kind and .metadata.name == $ref.name and
    .metadata.namespace == ($ref.namespace // $ns))] as $matches |
  if ($matches | length) != 1 or .spec.valuesFrom or .spec.postRenderers or .spec.targetNamespace
  then error("Unresolved source or unsupported render options for " + .metadata.name) end |
  .spec + {namespace: $ns, source: $matches[0].spec}' > "$work/releases"

git ls-files -z 'kubernetes/*.yaml' | xargs -0 yq -N 'select(.kind == "HelmRelease") | .metadata.namespace + "/" + .metadata.name' | sort > "$work/declared"
jq -r '.namespace + "/" + .releaseName' "$work/releases" | sort | diff -u "$work/declared" -

while read -r release; do
  namespace=$(jq -er .namespace <<< "$release")
  name=$(jq -er .releaseName <<< "$release")
  echo "Rendering $namespace/$name"
  if jq -e '.chartRef.kind == "OCIRepository"' <<< "$release" >/dev/null; then
    digest=$(jq -er '.source.ref.digest | select(test("^sha256:[a-f0-9]{64}$"))' <<< "$release")
    dir="$work/$digest"
    if [[ ! -d $dir ]]; then
      mkdir "$dir"
      helm pull "$(jq -er .source.url <<< "$release")@$digest" --destination "$dir"
    fi
    chart=("$dir"/*.tgz)
  else
    chart=("$(jq -er .chart.spec.chart <<< "$release")"
      --repo "$(jq -er .source.url <<< "$release")"
      --version "$(jq -er .chart.spec.version <<< "$release")")
  fi
  flags=(--include-crds)
  [[ $name == cilium ]] && flags=(--api-versions gateway.networking.k8s.io/v1/GatewayClass)
  output="$work/charts.yaml"
  if jq -e '.chartRef.name == "app-template"' <<< "$release" >/dev/null; then
    output="$work/apps.yaml"
  fi
  echo '---' >> "$output"
  jq '.values' <<< "$release" | helm template "$name" "${chart[@]}" --namespace "$namespace" \
    --kube-version "$kube_version" "${flags[@]}" --values - >> "$output"
done < "$work/releases"

schemas=$(nix build --no-link --print-out-paths .#kubernetes-schemas)
schema_version=${kube_version%.*}.0
kubeconform -strict -summary -kubernetes-version "$schema_version" -skip CustomResourceDefinition \
  -schema-location "$schemas/core/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json" \
  -schema-location "$schemas/crds/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
  "$work/cluster.yaml" "$work/standalone.yaml" "$work/charts.yaml" "$work/apps.yaml"

yq -o=json -I=0 '.' "$work/apps.yaml" | jq -es '
  (any(.[]; .kind == "PersistentVolumeClaim" and .metadata.namespace == "immich" and
      .metadata.name == "immich-database" and .spec.storageClassName == "app-data" and
      .metadata.annotations["helm.sh/resource-policy"] == "keep") and
    any(.[]; .kind == "Deployment" and .metadata.namespace == "immich" and .metadata.name == "immich-db" and
      any(.spec.template.spec.volumes[]?; .name == "database" and .persistentVolumeClaim.claimName == "immich-database"))
    or error("Immich PostgreSQL must keep using its retained immich-database claim")) and
  all(.[] | select(.kind == "Namespace");
    .metadata.labels["pod-security.kubernetes.io/enforce"] ==
      (if .metadata.name | IN("nextcloud", "plex") then "baseline" else "restricted" end)
    or error("Unexpected Pod Security level: " + .metadata.name)) and
  all(.[] | select(.kind | IN("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "Pod"));
    .metadata.name as $name |
    (.spec.jobTemplate.spec.template.spec // .spec.template.spec // .spec) as $pod |
    ($pod.automountServiceAccountToken == false and
      all($pod.containers[], $pod.initContainers[]?;
        (.image | test("@sha256:[a-f0-9]{64}$")) and
        .securityContext.allowPrivilegeEscalation == false and
        any(.securityContext.capabilities.drop[]?; . == "ALL") and
        .resources.requests.cpu and .resources.requests.memory and .resources.limits.memory))
    or error("Check token, image digest, privileges and resources: " + $name))'

yq -o=json -I=0 '.' "$work/cluster.yaml" "$work/apps.yaml" "$work/charts.yaml" | jq -es '
  map(select(.kind == "Namespace")) as $namespaces |
  map(select(.kind == "Service")) as $services |
  all(.[];
    (.kind | IN("Ingress", "GRPCRoute", "TCPRoute", "TLSRoute", "UDPRoute", "ListenerSet") | not) and
    (.kind != "Service" or
     (.spec.type | IN("LoadBalancer", "NodePort") | not) or
     (.metadata.namespace == "arrs" and .metadata.name == "qbittorrent-peers" and
      .metadata.annotations["lbipam.cilium.io/ips"] == "10.77.80.40" and
      .spec == {
        type: "LoadBalancer",
        allocateLoadBalancerNodePorts: false,
        externalTrafficPolicy: "Local",
        selector: {"app.kubernetes.io/instance": "qbittorrent", "app.kubernetes.io/controller": "app"},
        ports: [
          {name: "peers-tcp", port: 25565, targetPort: 25565, protocol: "TCP"},
          {name: "peers-udp", port: 25565, targetPort: 25565, protocol: "UDP"}
        ]
      }))) and
  all(.[] | select(.kind == "HTTPRoute");
    if .metadata.namespace == "gateways" then
      all(.spec.rules[]; has("backendRefs") | not) and all(.spec.parentRefs[]; .sectionName == "http")
    else
    .metadata.labels["access.elmurphy.com/class"] as $class |
    .metadata.namespace as $namespace |
    (["home", "media", "admin"] | index($class)) != null and
    any($namespaces[]; .metadata.name == $namespace and .metadata.labels["access.elmurphy.com/class"] == $class) and
    (.spec.parentRefs | length > 0 and all(.[];
      (.group // "gateway.networking.k8s.io") == "gateway.networking.k8s.io" and
      (.kind // "Gateway") == "Gateway" and
      .namespace == "gateways" and .name == $class and
      .sectionName == "https")) end) and
  all(.[] | select(.kind == "HTTPRoute");
    .metadata.namespace as $namespace |
    all(.spec.rules[]?.backendRefs[]?;
      . as $backend |
      ((.kind // "Service") == "Service" and (.group // "") == "" and
       (.namespace // $namespace) == $namespace and
       any($services[]; .metadata.name == $backend.name and .metadata.namespace == $namespace and
         any(.spec.ports[]; .port == $backend.port and (.protocol // "TCP") == "TCP")))
      or error("Invalid Service backend: \($namespace)/\(.name):\(.port)")))'

yq '.spec' kubernetes/monitoring/configs/rules.yaml > "$work/rules.yaml"
cp tests/monitoring/rules.test.yaml "$work/"
promtool check rules "$work/rules.yaml"
promtool test rules "$work/rules.test.yaml"
