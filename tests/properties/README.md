# Local property tests

Run from the repository root with Git and Nix. The flake supplies Node 24,
Bash 5, yq-go, Ansible Core and the Tree-sitter grammar pack. Hegel is a
test-only dependency, pinned in this directory. No application stack,
Docker daemon, vault, or hosted tenant is required.

```sh
nix shell .#property-tools --command npm ci --prefix tests/properties
nix shell .#property-tools --command npm --prefix tests/properties test
```

The required `comments / comments` CI job runs the suite on pull requests.
A failed property fails the job. Run one family by passing Node a test-name
pattern, for example:

```sh
nix shell .#property-tools --command node --test --test-name-pattern=mount-source-identity tests/properties/ansible.test.js
```

## What runs

Each test uses the name before the colon as its property ID. A check with
several syntax variants can have several independently shrinking tests.

- [Ansible](ansible.test.js) evaluates task predicates, template variables and
  rendered unit text, resolves the web and cron data paths, and sends nested
  YAML to the condition checker. The Python [adapter](observe.py) runs in a
  subprocess so thousands of examples reuse the same imports. It never runs a
  play or executes generated conditions. Only checked-in templates are trusted.
- [Compose](compose.test.js) runs the actual shell validators in temporary
  trees. The running-project comparison supplies a local command stub for
  Docker project labels. No check here proves Portainer ownership or Compose
  acceptance of malformed syntax.
- [Comment scanning](comments.test.js) exercises the repository scanners
  directly. [CLI agreement](comment-cli.test.js) compares explicit files
  against a private temporary Git index. The CLI comparison excludes the
  additional repository-wide policies tested separately.

[Hegel 0.6.6](https://www.npmjs.com/package/@hegeldev/hegel/v/0.6.6)
runs up to 2,000 generated examples per Python-backed property, and 100 for
each process-heavy CLI property. These are exploratory budgets, not measured
coverage. Shrinking, early failures and finite input spaces affect actual
counts. The missing-directory regression uses a single plain Node test.
Counterexample storage is disabled.

## Limits

No live mounts, systemd, router, Terraform apply, credentialed APIs, or
third-party UIs are exercised. Ansible template checks start from registered
command results, not the system calls producing them. The version cases test
numeric-prefix classification, not upstream release support. The suite does
not replace the existing playbook fixtures, raw and normalized Compose gates,
ast-grep rules, or cloud-init checks. See the separate [storage lab](../storage/README.md) for
directed VM tests; they are not part of this suite.
