package main

import (
	"bytes"
	"cmp"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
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

type object struct {
	APIVersion string `yaml:"apiVersion"`
	Kind       string
	Metadata   struct{ Name, Namespace string }
	Spec       yaml.Node
	raw        *yaml.Node
}

type fluxSpec struct {
	Path             string
	Wait             *bool
	HealthChecks     []yaml.Node `yaml:"healthChecks"`
	HealthCheckExprs []struct {
		APIVersion      string `yaml:"apiVersion"`
		Kind            string
		Current, Failed yaml.Node
		InProgress      yaml.Node `yaml:"inProgress"`
	} `yaml:"healthCheckExprs"`
}

type reference struct {
	Group, Kind, Name, Namespace string
	APIGroup                     string `yaml:"apiGroup"`
}

func decode(data []byte) ([]object, error) {
	d := yaml.NewDecoder(bytes.NewReader(data))
	var objects []object
	for {
		var node yaml.Node
		if err := d.Decode(&node); err == io.EOF {
			return objects, nil
		} else if err != nil {
			return nil, err
		}
		if len(node.Content) == 0 || node.Content[0].Kind != yaml.MappingNode {
			continue
		}
		var o object
		if err := node.Decode(&o); err != nil {
			return nil, err
		}
		o.raw = node.Content[0]
		objects = append(objects, o)
	}
}

func build(dir string) ([]object, error) {
	cmd := exec.Command("kustomize", "build", dir)
	cmd.Stderr = os.Stderr
	buf, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("kustomize build %s failed: %w", dir, err)
	}
	return decode(buf)
}

func references(node *yaml.Node) []reference {
	var refs []reference
	for i, n := range node.Content {
		if node.Kind == yaml.MappingNode && i%2 == 0 {
			continue
		}
		if node.Kind == yaml.MappingNode && node.Content[i-1].Value == "parametersRef" {
			entries := []*yaml.Node{n}
			if n.Kind == yaml.SequenceNode {
				entries = n.Content
			}
			for _, item := range entries {
				var r reference
				if item.Decode(&r) == nil && r.Kind != "" {
					refs = append(refs, r)
				}
			}
		} else {
			refs = append(refs, references(n)...)
		}
	}
	return refs
}

func (r reference) matches(class, target object) bool {
	if target.Kind != r.Kind || target.Kind == "Namespace" || target.Kind == "CustomResourceDefinition" || strings.HasSuffix(target.Kind, "Class") {
		return false
	}
	group, _, ok := strings.Cut(target.APIVersion, "/")
	if !ok {
		group = ""
	}
	return group == cmp.Or(r.Group, r.APIGroup) && (r.Name == "" || r.Name == target.Metadata.Name) &&
		target.Metadata.Namespace == cmp.Or(r.Namespace, class.Metadata.Namespace)
}

func check(env *cel.Env, root, file string, o object) []string {
	var spec fluxSpec
	if err := o.Spec.Decode(&spec); err != nil {
		return []string{fmt.Sprintf("%s: %v", file, err)}
	}
	var issues []string
	var objects []object
	for i, expr := range spec.HealthCheckExprs {
		for _, field := range []struct {
			name string
			node yaml.Node
		}{
			{"current", expr.Current}, {"failed", expr.Failed}, {"inProgress", expr.InProgress},
		} {
			if field.node.Kind == 0 && field.name != "current" {
				continue
			}
			_, diagnostic := env.Parse(field.node.Value)
			if diagnostic != nil && diagnostic.Err() != nil {
				err := diagnostic.Err()
				issues = append(issues, fmt.Sprintf("%s:%d: Kustomization %s healthCheckExprs[%d].%s (%s) invalid CEL: %v; %s", file, cmp.Or(field.node.Line, o.Spec.Line), o.Metadata.Name, i, field.name, expr.Kind, err, celFix))
			}
		}
		if !strings.HasSuffix(expr.Kind, "Class") || spec.Path == "" || (spec.Wait != nil && !*spec.Wait && len(spec.HealthChecks) == 0) {
			continue
		}
		if objects == nil {
			dir := strings.TrimPrefix(strings.TrimSpace(spec.Path), "/")
			if !filepath.IsLocal(dir) {
				return append(issues, fmt.Sprintf("%s: spec.path %q escapes repository root", file, spec.Path))
			}
			var err error
			objects, err = build(filepath.Join(root, dir))
			if err != nil {
				return append(issues, fmt.Sprintf("%s: %v", file, err))
			}
		}
		for _, class := range objects {
			if class.Kind != expr.Kind || (expr.APIVersion != "" && class.APIVersion != expr.APIVersion) {
				continue
			}
			for _, ref := range references(class.raw) {
				for _, target := range objects {
					if ref.matches(class, target) {
						issues = append(issues, fmt.Sprintf("%s:%d: Kustomization %s waits on %s %s before %s %s; %s", file, expr.Current.Line, o.Metadata.Name, class.Kind, class.Metadata.Name, target.Kind, filepath.ToSlash(filepath.Join(target.Metadata.Namespace, target.Metadata.Name)), classSelfWaitFix))
					}
				}
			}
		}
	}
	return issues
}

func checkRepo(root string) ([]string, error) {
	env, err := newFluxCELEnv()
	if err != nil {
		return nil, err
	}
	const home = "kubernetes/clusters/home/"
	var problems, declared, rendered []string
	var hasRoot bool
	err = fs.WalkDir(os.DirFS(root), "kubernetes", func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		ext := strings.ToLower(filepath.Ext(path))
		if entry.IsDir() || (ext != ".yaml" && ext != ".yml") {
			return nil
		}
		var objects []object
		isRoot := path == home+"kustomization.yaml"
		if isRoot {
			hasRoot = true
			objects, err = build(filepath.Join(root, home))
			path += " (rendered)"
		} else {
			data, readErr := os.ReadFile(filepath.Join(root, path))
			if readErr != nil {
				return readErr
			}
			objects, err = decode(data)
		}
		if err != nil {
			return fmt.Errorf("%s: %w", path, err)
		}
		for _, o := range objects {
			if o.Kind != "Kustomization" || !strings.HasPrefix(o.APIVersion, fluxKustomizationPrefix) {
				continue
			}
			id := o.Metadata.Namespace + "/" + o.Metadata.Name
			if isRoot {
				rendered = append(rendered, id)
			} else if strings.HasPrefix(path, home) {
				declared = append(declared, id)
			}
			problems = append(problems, check(env, root, path, o)...)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	slices.Sort(declared)
	slices.Sort(rendered)
	if hasRoot && !slices.Equal(declared, rendered) {
		problems = append(problems, fmt.Sprintf("%s: Flux Kustomizations differ: declared %v, rendered %v", home, declared, rendered))
	}
	return problems, nil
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
