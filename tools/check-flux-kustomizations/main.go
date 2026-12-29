package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strings"

	"cel.dev/cel-go/cel"
	"cel.dev/cel-go/ext"
	"go.yaml.in/yaml/v3"
)

const (
	fluxKustomizationPrefix = "kustomize.toolkit.fluxcd.io/"
	celFix                  = "fix the CEL expression so Flux can parse it (for example, has() requires a field selection such as has(status.conditions))"
	classSelfWaitFix        = "drop that health check, or move the referenced objects to an earlier step"
)

type healthCheckExpr struct {
	APIVersion     string
	Kind           string
	Current        string
	CurrentSet     bool
	CurrentLine    int
	Failed         string
	FailedLine     int
	InProgress     string
	InProgressLine int
	Line           int
}

type fluxKustomization struct {
	File             string
	Line             int
	Name             string
	Namespace        string
	Path             string
	Wait             *bool
	HasHealthChecks  bool
	HealthCheckExprs []healthCheckExpr
}

type k8sObject struct {
	APIVersion string
	Kind       string
	Name       string
	Namespace  string
	Raw        map[string]any
}

type parametersRef struct {
	Group     string
	Kind      string
	Name      string
	Namespace string
}

func newFluxCELEnv() (*cel.Env, error) {
	return cel.NewEnv(
		cel.HomogeneousAggregateLiterals(),
		cel.EagerlyValidateDeclarations(true),
		cel.DefaultUTCTimeZone(true),
		cel.CrossTypeNumericComparisons(true),
		cel.OptionalTypes(),
		ext.Strings(),
		ext.Sets(),
		ext.Encoders(),
	)
}

func mappingLookup(node *yaml.Node, key string) *yaml.Node {
	if node == nil || node.Kind != yaml.MappingNode {
		return nil
	}
	for i := 0; i+1 < len(node.Content); i += 2 {
		if node.Content[i].Value == key {
			return node.Content[i+1]
		}
	}
	return nil
}

func stringValue(node *yaml.Node) string {
	if node == nil || node.Kind != yaml.ScalarNode {
		return ""
	}
	return node.Value
}

func boolPtr(node *yaml.Node) *bool {
	if node == nil || node.Kind != yaml.ScalarNode {
		return nil
	}
	var val bool
	if err := node.Decode(&val); err != nil {
		return nil
	}
	return &val
}

func parseHealthCheckExprs(node *yaml.Node) []healthCheckExpr {
	if node == nil || node.Kind != yaml.SequenceNode {
		return nil
	}
	exprs := make([]healthCheckExpr, 0, len(node.Content))
	for _, item := range node.Content {
		if item.Kind != yaml.MappingNode {
			continue
		}
		entry := healthCheckExpr{
			APIVersion: stringValue(mappingLookup(item, "apiVersion")),
			Kind:       stringValue(mappingLookup(item, "kind")),
			Line:       item.Line,
		}
		if cur := mappingLookup(item, "current"); cur != nil {
			entry.Current = stringValue(cur)
			entry.CurrentSet = true
			entry.CurrentLine = cur.Line
		} else {
			entry.CurrentLine = item.Line
		}
		if failed := mappingLookup(item, "failed"); failed != nil {
			entry.Failed = stringValue(failed)
			entry.FailedLine = failed.Line
		}
		if inProgress := mappingLookup(item, "inProgress"); inProgress != nil {
			entry.InProgress = stringValue(inProgress)
			entry.InProgressLine = inProgress.Line
		}
		exprs = append(exprs, entry)
	}
	return exprs
}

func parseFluxKustomizationsFromFile(relPath string, data []byte) ([]fluxKustomization, error) {
	dec := yaml.NewDecoder(bytes.NewReader(data))
	var results []fluxKustomization
	for {
		var doc yaml.Node
		err := dec.Decode(&doc)
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("%s: failed to parse YAML: %w", relPath, err)
		}
		if doc.Kind != yaml.DocumentNode || len(doc.Content) == 0 {
			continue
		}
		root := doc.Content[0]
		if root.Kind != yaml.MappingNode {
			continue
		}
		apiVersion := stringValue(mappingLookup(root, "apiVersion"))
		kind := stringValue(mappingLookup(root, "kind"))
		if kind != "Kustomization" || !strings.HasPrefix(apiVersion, fluxKustomizationPrefix) {
			continue
		}
		meta := mappingLookup(root, "metadata")
		spec := mappingLookup(root, "spec")
		name := stringValue(mappingLookup(meta, "name"))
		if name == "" {
			name = "<unnamed>"
		}
		hcNode := mappingLookup(spec, "healthChecks")
		ks := fluxKustomization{
			File:             relPath,
			Line:             root.Line,
			Name:             name,
			Namespace:        stringValue(mappingLookup(meta, "namespace")),
			Path:             stringValue(mappingLookup(spec, "path")),
			Wait:             boolPtr(mappingLookup(spec, "wait")),
			HasHealthChecks:  hcNode != nil && hcNode.Kind == yaml.SequenceNode && len(hcNode.Content) > 0,
			HealthCheckExprs: parseHealthCheckExprs(mappingLookup(spec, "healthCheckExprs")),
		}
		results = append(results, ks)
	}
	return results, nil
}

func collapseWhitespace(s string) string {
	return strings.Join(strings.Fields(s), " ")
}

func checkCELExpressions(env *cel.Env, ks fluxKustomization) []string {
	var violations []string
	for idx, expr := range ks.HealthCheckExprs {
		kindLabel := expr.Kind
		if kindLabel == "" {
			kindLabel = expr.APIVersion
		}
		type fieldCheck struct {
			name     string
			value    string
			line     int
			required bool
		}
		fields := []fieldCheck{
			{name: "current", value: expr.Current, line: expr.CurrentLine, required: true},
			{name: "failed", value: expr.Failed, line: expr.FailedLine, required: false},
			{name: "inProgress", value: expr.InProgress, line: expr.InProgressLine, required: false},
		}
		for _, field := range fields {
			if !field.required && field.value == "" {
				continue
			}
			line := field.line
			if line == 0 {
				line = expr.Line
			}
			if strings.TrimSpace(field.value) == "" {
				violations = append(violations, fmt.Sprintf(
					"%s:%d: Kustomization '%s' healthCheckExprs[%d].%s (%s) has empty CEL expression; %s",
					ks.File, line, ks.Name, idx, field.name, kindLabel, celFix,
				))
				continue
			}
			_, iss := env.Parse(field.value)
			if iss != nil && iss.Err() != nil {
				violations = append(violations, fmt.Sprintf(
					"%s:%d: Kustomization '%s' healthCheckExprs[%d].%s (%s) has invalid CEL (%s); %s",
					ks.File, line, ks.Name, idx, field.name, kindLabel, collapseWhitespace(iss.Err().Error()), celFix,
				))
			}
		}
	}
	return violations
}

func resolveSpecPath(repoRoot string, specPath string) (string, error) {
	trimmed := strings.TrimPrefix(strings.TrimSpace(specPath), "/")
	cleaned := filepath.Clean(trimmed)
	target := filepath.Join(repoRoot, cleaned)
	rel, err := filepath.Rel(repoRoot, target)
	if err != nil {
		return "", err
	}
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("spec.path %q escapes repository root", specPath)
	}
	return target, nil
}

func renderKustomize(targetDir string) ([]byte, error) {
	cmd := exec.Command("kustomize", "build", targetDir)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return nil, fmt.Errorf("kustomize build %s failed: %s", targetDir, collapseWhitespace(msg))
	}

	return stdout.Bytes(), nil
}

func buildKustomizeResources(targetDir string) ([]k8sObject, error) {
	data, err := renderKustomize(targetDir)
	if err != nil {
		return nil, err
	}
	dec := yaml.NewDecoder(bytes.NewReader(data))
	var objs []k8sObject
	for {
		var raw map[string]any
		err := dec.Decode(&raw)
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("failed to parse kustomize output for %s: %w", targetDir, err)
		}
		if len(raw) == 0 {
			continue
		}
		objs = append(objs, decodeK8sObject(raw))
	}
	return objs, nil
}

func decodeK8sObject(raw map[string]any) k8sObject {
	obj := k8sObject{
		APIVersion: mapString(raw, "apiVersion"),
		Kind:       mapString(raw, "kind"),
		Raw:        raw,
	}
	if meta, ok := raw["metadata"].(map[string]any); ok {
		obj.Name = mapString(meta, "name")
		obj.Namespace = mapString(meta, "namespace")
	}
	return obj
}

func mapString(m map[string]any, key string) string {
	if v, ok := m[key].(string); ok {
		return v
	}
	return ""
}

func extractParametersRefs(value any) []parametersRef {
	var refs []parametersRef
	switch typed := value.(type) {
	case map[string]any:
		for k, v := range typed {
			if k == "parametersRef" {
				refs = append(refs, decodeParametersRefValue(v)...)
				continue
			}
			refs = append(refs, extractParametersRefs(v)...)
		}
	case []any:
		for _, elem := range typed {
			refs = append(refs, extractParametersRefs(elem)...)
		}
	}
	return refs
}

func decodeParametersRefValue(value any) []parametersRef {
	switch typed := value.(type) {
	case map[string]any:
		if ref, ok := decodeSingleParametersRef(typed); ok {
			return []parametersRef{ref}
		}
	case []any:
		var refs []parametersRef
		for _, elem := range typed {
			if m, ok := elem.(map[string]any); ok {
				if ref, ok := decodeSingleParametersRef(m); ok {
					refs = append(refs, ref)
				}
			}
		}
		return refs
	}
	return nil
}

func decodeSingleParametersRef(m map[string]any) (parametersRef, bool) {
	kind := mapString(m, "kind")
	if kind == "" {
		return parametersRef{}, false
	}
	group := mapString(m, "group")
	if group == "" {
		group = mapString(m, "apiGroup")
	}
	return parametersRef{
		Group:     group,
		Kind:      kind,
		Name:      mapString(m, "name"),
		Namespace: mapString(m, "namespace"),
	}, true
}

func apiGroup(apiVersion string) string {
	if group, _, ok := strings.Cut(apiVersion, "/"); ok {
		return group
	}
	return ""
}

func isFirstPhaseKind(kind string) bool {
	return kind == "Namespace" ||
		kind == "CustomResourceDefinition" ||
		strings.HasSuffix(kind, "Class")
}

func refMatchesObject(cls k8sObject, ref parametersRef, target k8sObject) bool {
	if target.Kind != ref.Kind {
		return false
	}
	if apiGroup(target.APIVersion) != ref.Group {
		return false
	}
	if ref.Name != "" && target.Name != ref.Name {
		return false
	}
	if ref.Namespace != "" {
		return target.Namespace == ref.Namespace
	}
	if cls.Namespace != "" {
		return target.Namespace == cls.Namespace
	}
	return target.Namespace == ""
}

func formatObjectRef(obj k8sObject) string {
	if obj.Namespace != "" {
		return fmt.Sprintf("%s %s/%s", obj.Kind, obj.Namespace, obj.Name)
	}
	return fmt.Sprintf("%s %s", obj.Kind, obj.Name)
}

func checkClassSelfWait(repoRoot string, ks fluxKustomization) []string {
	if ks.Wait != nil && !*ks.Wait && !ks.HasHealthChecks {
		return nil
	}
	var classExprs []healthCheckExpr
	for _, expr := range ks.HealthCheckExprs {
		if strings.HasSuffix(expr.Kind, "Class") {
			classExprs = append(classExprs, expr)
		}
	}
	if len(classExprs) == 0 || strings.TrimSpace(ks.Path) == "" {
		return nil
	}

	targetDir, err := resolveSpecPath(repoRoot, ks.Path)
	if err != nil {
		return []string{fmt.Sprintf(
			"%s:%d: Kustomization '%s' has invalid spec.path '%s': %s",
			ks.File, ks.Line, ks.Name, ks.Path, err.Error(),
		)}
	}

	objs, err := buildKustomizeResources(targetDir)
	if err != nil {
		return []string{fmt.Sprintf(
			"%s:%d: Kustomization '%s' waits on class health checks but %s",
			ks.File, ks.Line, ks.Name, err.Error(),
		)}
	}

	var violations []string
	for _, expr := range classExprs {
		var matches []string
		seen := make(map[string]struct{})
		for _, cls := range objs {
			if cls.Kind != expr.Kind {
				continue
			}
			if expr.APIVersion != "" && cls.APIVersion != expr.APIVersion {
				continue
			}
			for _, ref := range extractParametersRefs(cls.Raw) {
				for _, target := range objs {
					if isFirstPhaseKind(target.Kind) {
						continue
					}
					if refMatchesObject(cls, ref, target) {
						pair := fmt.Sprintf("%s -> %s", cls.Name, formatObjectRef(target))
						if _, ok := seen[pair]; !ok {
							seen[pair] = struct{}{}
							matches = append(matches, pair)
						}
					}
				}
			}
		}
		if len(matches) > 0 {
			sort.Strings(matches)
			violations = append(violations, fmt.Sprintf(
				"%s:%d: Kustomization '%s' healthCheckExprs waits on %s, which Flux applies before its parametersRef targets in '%s' (%s); %s",
				ks.File, expr.Line, ks.Name, expr.Kind, ks.Path, strings.Join(matches, ", "), classSelfWaitFix,
			))
		}
	}
	return violations
}

func checkRepo(repoRoot string) ([]string, error) {
	absRoot, err := filepath.Abs(repoRoot)
	if err != nil {
		return nil, err
	}
	kubeDir := filepath.Join(absRoot, "kubernetes")
	info, err := os.Stat(kubeDir)
	if err != nil || !info.IsDir() {
		return nil, fmt.Errorf("kubernetes directory not found under %s", absRoot)
	}

	env, err := newFluxCELEnv()
	if err != nil {
		return nil, fmt.Errorf("failed to initialize CEL environment: %w", err)
	}

	var yamlFiles []string
	err = filepath.WalkDir(kubeDir, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.IsDir() {
			return nil
		}
		extLower := strings.ToLower(filepath.Ext(d.Name()))
		if extLower == ".yaml" || extLower == ".yml" {
			yamlFiles = append(yamlFiles, path)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Strings(yamlFiles)

	const home = "kubernetes/clusters/home/"
	var declared, rendered []string
	var violations []string
	var explicitRoot bool
	for _, fullPath := range yamlFiles {
		relPath, err := filepath.Rel(absRoot, fullPath)
		if err != nil {
			return nil, err
		}
		relPosix := filepath.ToSlash(relPath)
		var data []byte
		isRoot := relPosix == home+"kustomization.yaml"
		if isRoot {
			explicitRoot = true
			data, err = renderKustomize(filepath.Dir(fullPath))
			relPosix += " (rendered)"
		} else {
			data, err = os.ReadFile(fullPath)
		}
		if err != nil {
			return nil, err
		}
		kustomizations, err := parseFluxKustomizationsFromFile(relPosix, data)
		if err != nil {
			violations = append(violations, err.Error())
			continue
		}
		for _, ks := range kustomizations {
			if isRoot {
				rendered = append(rendered, ks.Namespace+"/"+ks.Name)
			} else if strings.HasPrefix(relPosix, home) {
				declared = append(declared, ks.Namespace+"/"+ks.Name)
			}
			violations = append(violations, checkCELExpressions(env, ks)...)
			violations = append(violations, checkClassSelfWait(absRoot, ks)...)
		}
	}
	if explicitRoot {
		sort.Strings(declared)
		sort.Strings(rendered)
		if !slices.Equal(declared, rendered) {
			violations = append(violations, fmt.Sprintf("%s: Flux Kustomizations differ: declared %v, rendered %v", home, declared, rendered))
		}
	}
	return violations, nil
}

func writeFixtureFiles(root string, files map[string]string) error {
	for rel, content := range files {
		full := filepath.Join(root, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			return err
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			return err
		}
	}
	return nil
}

func hasViolationContaining(violations []string, needles ...string) bool {
	for _, v := range violations {
		allFound := true
		for _, needle := range needles {
			if !strings.Contains(v, needle) {
				allFound = false
				break
			}
		}
		if allFound {
			return true
		}
	}
	return false
}

func runSelfTests() []string {
	var failures []string
	tmpDir, err := os.MkdirTemp("", "check-flux-kustomizations-test-")
	if err != nil {
		return []string{fmt.Sprintf("failed to create temp dir: %v", err)}
	}
	defer os.RemoveAll(tmpDir)

	validRoot := filepath.Join(tmpDir, "valid")
	validFiles := map[string]string{
		"kubernetes/clusters/home/valid.yaml": `apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: gateways
  namespace: flux-system
spec:
  path: ./kubernetes/configs/gateways
  wait: true
  healthCheckExprs:
    - apiVersion: gateway.networking.k8s.io/v1
      kind: Gateway
      current: has(status.conditions) && status.conditions.exists(c, c.type == 'Programmed' && c.status == 'True')
      inProgress: status.?conditions.orValue([]).exists(c, c.type == 'Programmed' && c.status == 'Unknown')
      failed: status.conditions.exists(c, c.type == 'Programmed' && c.status == 'False')
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: classes-only
  namespace: flux-system
spec:
  path: ./kubernetes/configs/classes-only
  wait: true
  healthCheckExprs:
    - apiVersion: gateway.networking.k8s.io/v1
      kind: GatewayClass
      current: has(status.conditions) && status.conditions.exists(c, c.type == 'Accepted' && c.status == 'True')
    - apiVersion: storage.k8s.io/v1
      kind: StorageClass
      current: metadata.name.startsWith('fast-')
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: disabled-wait
  namespace: flux-system
spec:
  path: ./kubernetes/configs/gateways
  wait: false
  healthCheckExprs:
    - apiVersion: gateway.networking.k8s.io/v1
      kind: GatewayClass
      current: has(status.conditions) && status.conditions.exists(c, c.type == 'Accepted' && c.status == 'True')
`,
		"kubernetes/configs/gateways/kustomization.yaml": `apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - manifests.yaml
`,
		"kubernetes/configs/gateways/manifests.yaml": `apiVersion: cilium.io/v2alpha1
kind: CiliumGatewayClassConfig
metadata:
  name: home
  namespace: gateways
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: cilium-home
spec:
  controllerName: io.cilium/gateway-controller
  parametersRef:
    group: cilium.io
    kind: CiliumGatewayClassConfig
    name: home
    namespace: gateways
`,
		"kubernetes/configs/classes-only/kustomization.yaml": `apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - manifests.yaml
`,
		"kubernetes/configs/classes-only/manifests.yaml": `apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: external-cfg
spec:
  controllerName: io.cilium/gateway-controller
  parametersRef:
    group: cilium.io
    kind: CiliumGatewayClassConfig
    name: precreated
    namespace: gateways
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: fast-lvm
provisioner: example.invalid/csi
`,
	}
	if err := writeFixtureFiles(validRoot, validFiles); err != nil {
		return []string{fmt.Sprintf("failed to write valid fixture: %v", err)}
	}
	validViolations, err := checkRepo(validRoot)
	if err != nil {
		failures = append(failures, fmt.Sprintf("self-test 'valid' returned error: %v", err))
	} else if len(validViolations) > 0 {
		failures = append(failures, fmt.Sprintf("self-test 'valid' unexpectedly failed: %v", validViolations))
	}

	invalidRoot := filepath.Join(tmpDir, "invalid")
	invalidFiles := map[string]string{
		"kubernetes/clusters/home/broken.yaml": `apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: bad-cel
  namespace: flux-system
spec:
  path: ./kubernetes/configs/empty
  wait: true
  healthCheckExprs:
    - apiVersion: external-secrets.io/v1
      kind: ExternalSecret
      current: has(status) && has(status.conditions)
      failed: status.conditions ==
      inProgress: has(metadata)
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: gateways-self-wait
  namespace: flux-system
spec:
  path: ./kubernetes/configs/gateways
  wait: true
  healthCheckExprs:
    - apiVersion: gateway.networking.k8s.io/v1
      kind: GatewayClass
      current: has(status.conditions) && status.conditions.exists(c, c.type == 'Accepted' && c.status == 'True')
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: custom-class-self-wait
  namespace: flux-system
spec:
  path: ./kubernetes/configs/custom
  wait: true
  healthCheckExprs:
    - apiVersion: example.invalid/v1
      kind: CustomClass
      current: has(status.ready) && status.ready
`,
		"kubernetes/configs/gateways/kustomization.yaml": `apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - manifests.yaml
`,
		"kubernetes/configs/gateways/manifests.yaml": `apiVersion: cilium.io/v2alpha1
kind: CiliumGatewayClassConfig
metadata:
  name: home
  namespace: gateways
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: cilium-home
spec:
  controllerName: io.cilium/gateway-controller
  parametersRef:
    group: cilium.io
    kind: CiliumGatewayClassConfig
    name: home
    namespace: gateways
`,
		"kubernetes/configs/custom/kustomization.yaml": `apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - manifests.yaml
`,
		"kubernetes/configs/custom/manifests.yaml": `apiVersion: v1
kind: ConfigMap
metadata:
  name: class-params
  namespace: default
---
apiVersion: example.invalid/v1
kind: CustomClass
metadata:
  name: my-class
spec:
  parametersRef:
    kind: ConfigMap
    name: class-params
    namespace: default
`,
	}
	if err := writeFixtureFiles(invalidRoot, invalidFiles); err != nil {
		return []string{fmt.Sprintf("failed to write invalid fixture: %v", err)}
	}
	invalidViolations, err := checkRepo(invalidRoot)
	if err != nil {
		failures = append(failures, fmt.Sprintf("self-test 'invalid' returned error: %v", err))
		return failures
	}

	expected := []struct {
		label   string
		needles []string
	}{
		{"cel-has-status", []string{"bad-cel", "healthCheckExprs[0].current", "invalid CEL", celFix}},
		{"cel-failed-syntax", []string{"bad-cel", "healthCheckExprs[0].failed", "invalid CEL", celFix}},
		{"cel-inprogress-has", []string{"bad-cel", "healthCheckExprs[0].inProgress", "invalid CEL", celFix}},
		{"gatewayclass-self-wait", []string{"gateways-self-wait", "GatewayClass", "CiliumGatewayClassConfig gateways/home", classSelfWaitFix}},
		{"customclass-core-self-wait", []string{"custom-class-self-wait", "CustomClass", "ConfigMap default/class-params", classSelfWaitFix}},
	}
	for _, tc := range expected {
		if !hasViolationContaining(invalidViolations, tc.needles...) {
			failures = append(failures, fmt.Sprintf(
				"self-test '%s' missing expected violation matching %v; got: %v",
				tc.label, tc.needles, invalidViolations,
			))
		}
	}
	if len(invalidViolations) != len(expected) {
		failures = append(failures, fmt.Sprintf(
			"self-test 'invalid' expected %d violations, got %d: %v",
			len(expected), len(invalidViolations), invalidViolations,
		))
	}

	return failures
}

func main() {
	root := flag.String("root", ".", "Path to the repository root containing kubernetes/.")
	selfTest := flag.Bool("self-test", false, "Run built-in self-tests with temporary fixtures.")
	flag.Parse()

	if *selfTest {
		failures := runSelfTests()
		if len(failures) > 0 {
			for _, f := range failures {
				fmt.Fprintln(os.Stderr, f)
			}
			os.Exit(1)
		}
		fmt.Println("Flux Kustomization health check self-tests passed.")
		os.Exit(0)
	}

	violations, err := checkRepo(*root)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	if len(violations) > 0 {
		for _, v := range violations {
			fmt.Fprintln(os.Stderr, v)
		}
		os.Exit(1)
	}
}
