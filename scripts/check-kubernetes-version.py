#!/usr/bin/env python3
"""Ensure Kubernetes workflows and runbooks read kubernetes/version instead of hard-coding a version."""

from __future__ import annotations

import argparse
import pathlib
import re
import subprocess
import sys
import tempfile

VERSION_FILE = "kubernetes/version"
WORKFLOW_FILE = ".github/workflows/_quality-gate.yaml"
RUNBOOK_FILE = "docs/runbooks/install-cluster.md"
CHECKED_FILES = (WORKFLOW_FILE, RUNBOOK_FILE)

SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")
VERSION_FLAG_RE = re.compile(
    r"(?P<flag>--?(?:kubernetes-version|kube-version))"
    r"(?:(?:[ \t]|\\\r?\n)+|=)"
    r"""(?P<quote>['"]?)v?(?P<version>\d+\.\d+(?:\.\d+)?)(?P=quote)"""
    r"(?![A-Za-z0-9_.-])"
)
VERSION_ASSIGN_RE = re.compile(
    r"\b(?P<name>(?:kube(?:rnetes)?|schema)_version)="
    r"""(?P<quote>['"]?)v?(?P<version>\d+\.\d+(?:\.\d+)?)(?P=quote)"""
    r"(?![A-Za-z0-9_.-])",
    re.IGNORECASE,
)
KUBECONFORM_CLUSTER_VERSION_RE = re.compile(
    r"\bkubeconform\b(?:\\\r?\n|[^;\n|&])*?"
    r"(?P<flag>--?kubernetes-version)"
    r"(?:(?:[ \t]|\\\r?\n)+|=)"
    r"""(?P<quote>['"]?)(?P<value>\$\{?kube(?:rnetes)?_version\}?|\$\(\s*<\s*kubernetes/version\s*\))(?P=quote)"""
    r"(?![A-Za-z0-9_.-])"
)


def read_expected_version(repo_root: pathlib.Path) -> tuple[str | None, list[str]]:
    path = repo_root / VERSION_FILE
    if not path.is_file():
        return None, [
            f"{VERSION_FILE}: missing file; create {VERSION_FILE} containing the cluster Kubernetes version (for example '1.36.8')"
        ]
    raw = path.read_text(encoding="utf-8")
    lines = raw.splitlines()
    if len(lines) != 1 or not SEMVER_RE.match(lines[0]):
        return None, [
            f"{VERSION_FILE}: expected a single X.Y.Z Kubernetes version (for example '1.36.8'), got {raw!r}"
        ]
    return lines[0], []


def format_hardcoded_violation(
    rel: str,
    lineno: int,
    label: str,
    found: str,
    expected: str,
) -> str:
    if label.lower() == "schema_version":
        return (
            f"{rel}:{lineno}: {label} hard-codes Kubernetes schema version '{found}'; "
            "derive it from the pinned .#kubernetes-schemas output instead"
        )
    if found != expected:
        return (
            f"{rel}:{lineno}: {label} hard-codes Kubernetes version '{found}', "
            f"which differs from {VERSION_FILE} ('{expected}'); "
            f"read {VERSION_FILE} instead (or update {VERSION_FILE} if upgrading the cluster)"
        )
    return (
        f"{rel}:{lineno}: {label} hard-codes Kubernetes version '{found}'; "
        f"read {VERSION_FILE} instead so versions stay in sync"
    )


def scan_file(rel: str, content: str, expected: str) -> list[str]:
    violations: list[str] = []
    if rel == WORKFLOW_FILE and VERSION_FILE not in content:
        violations.append(
            f"{rel}: does not reference {VERSION_FILE}; read the Kubernetes version from {VERSION_FILE}"
        )
    for match in VERSION_FLAG_RE.finditer(content):
        lineno = content.count("\n", 0, match.start()) + 1
        violations.append(
            format_hardcoded_violation(
                rel,
                lineno,
                match.group("flag"),
                match.group("version"),
                expected,
            )
        )
    for match in VERSION_ASSIGN_RE.finditer(content):
        lineno = content.count("\n", 0, match.start()) + 1
        violations.append(
            format_hardcoded_violation(
                rel,
                lineno,
                match.group("name"),
                match.group("version"),
                expected,
            )
        )
    for match in KUBECONFORM_CLUSTER_VERSION_RE.finditer(content):
        lineno = content.count("\n", 0, match.start("flag")) + 1
        violations.append(
            f"{rel}:{lineno}: kubeconform {match.group('flag')} uses cluster version "
            f"'{match.group('value')}'; derive the schema version from the pinned "
            ".#kubernetes-schemas output instead"
        )
    return violations


def check_repo(repo_root: pathlib.Path) -> list[str]:
    expected, violations = read_expected_version(repo_root)
    if expected is None:
        return violations
    for rel in CHECKED_FILES:
        path = repo_root / rel
        if not path.is_file():
            violations.append(f"{rel}: missing expected file")
            continue
        violations.extend(scan_file(rel, path.read_text(encoding="utf-8"), expected))
    return violations


def resolve_repo_root(root: pathlib.Path | None) -> pathlib.Path:
    if root is not None:
        return root.resolve()
    output = subprocess.check_output(
        ["git", "rev-parse", "--show-toplevel"],
        text=True,
    ).strip()
    return pathlib.Path(output)


def write_fixture(base: pathlib.Path, files: dict[str, str]) -> pathlib.Path:
    for rel, content in files.items():
        target = base / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    return base


def run_self_tests() -> list[str]:
    failures: list[str] = []
    clean_workflow = (
        "kube_version=$(<kubernetes/version)\n"
        "schemas=$(nix build --no-link --print-out-paths .#kubernetes-schemas)\n"
        'schema_dirs=("$schemas"/core/v*-standalone-strict/)\n'
        "schema_version=${schema_dirs[0]%/}\n"
        "schema_version=${schema_version##*/}\n"
        "schema_version=${schema_version#v}\n"
        "schema_version=${schema_version%-standalone-strict}\n"
        'kubeconform -strict -kubernetes-version "${schema_version}"\n'
        'helm template app chart --kube-version "${kube_version}"\n'
    )
    clean_runbook = (
        '"$PRIVATE/talosctl" gen config talos-home https://10.77.20.20:6443 \\\n'
        '  --kubernetes-version "$(<kubernetes/version)"\n'
    )

    with tempfile.TemporaryDirectory(prefix="kube-version-test-") as tmp:
        tmp_path = pathlib.Path(tmp)

        clean = write_fixture(
            tmp_path / "clean",
            {
                VERSION_FILE: "1.36.8\n",
                WORKFLOW_FILE: clean_workflow,
                RUNBOOK_FILE: clean_runbook,
            },
        )
        clean_violations = check_repo(clean)
        if clean_violations:
            failures.append(f"self-test 'clean' unexpectedly failed: {clean_violations}")

        cases = [
            (
                "workflow-kubeconform-drift",
                {
                    VERSION_FILE: "1.36.8\n",
                    WORKFLOW_FILE: (
                        "kube_version=$(<kubernetes/version)\n"
                        "kubeconform -kubernetes-version 1.36.0\n"
                    ),
                    RUNBOOK_FILE: clean_runbook,
                },
                "differs from kubernetes/version ('1.36.8'); read kubernetes/version instead",
            ),
            (
                "workflow-helm-drift",
                {
                    VERSION_FILE: "1.36.8\n",
                    WORKFLOW_FILE: (
                        "kube_version=$(<kubernetes/version)\n"
                        "helm template app chart --kube-version=1.36.0\n"
                    ),
                    RUNBOOK_FILE: clean_runbook,
                },
                "--kube-version hard-codes Kubernetes version '1.36.0', which differs from kubernetes/version ('1.36.8')",
            ),
            (
                "workflow-assign-drift",
                {
                    VERSION_FILE: "1.36.8\n",
                    WORKFLOW_FILE: (
                        "kube_version=1.36.0\n"
                        "cat kubernetes/version\n"
                    ),
                    RUNBOOK_FILE: clean_runbook,
                },
                "kube_version hard-codes Kubernetes version '1.36.0', which differs from kubernetes/version ('1.36.8')",
            ),
            (
                "workflow-hardcoded-matching",
                {
                    VERSION_FILE: "1.36.8\n",
                    WORKFLOW_FILE: (
                        "kube_version=$(<kubernetes/version)\n"
                        "kubeconform -kubernetes-version 1.36.8\n"
                    ),
                    RUNBOOK_FILE: clean_runbook,
                },
                "hard-codes Kubernetes version '1.36.8'; read kubernetes/version instead",
            ),
            (
                "workflow-missing-source-read",
                {
                    VERSION_FILE: "1.36.8\n",
                    WORKFLOW_FILE: 'helm template app chart --kube-version "${kube_version}"\n',
                    RUNBOOK_FILE: clean_runbook,
                },
                "does not reference kubernetes/version",
            ),
            (
                "workflow-kubeconform-cluster-version",
                {
                    VERSION_FILE: "1.36.8\n",
                    WORKFLOW_FILE: (
                        "kube_version=$(<kubernetes/version)\n"
                        'kubeconform -strict -summary -kubernetes-version "${kube_version}"\n'
                    ),
                    RUNBOOK_FILE: clean_runbook,
                },
                "derive the schema version from the pinned .#kubernetes-schemas output",
            ),
            (
                "workflow-schema-version-hardcoded",
                {
                    VERSION_FILE: "1.36.8\n",
                    WORKFLOW_FILE: (
                        "kube_version=$(<kubernetes/version)\n"
                        "schema_version=1.36.0\n"
                        'kubeconform -kubernetes-version "${schema_version}"\n'
                    ),
                    RUNBOOK_FILE: clean_runbook,
                },
                "schema_version hard-codes Kubernetes schema version '1.36.0'; derive it from the pinned .#kubernetes-schemas output",
            ),
            (
                "runbook-drift",
                {
                    VERSION_FILE: "1.36.8\n",
                    WORKFLOW_FILE: clean_workflow,
                    RUNBOOK_FILE: "talosctl gen config --kubernetes-version 1.36.0\n",
                },
                "--kubernetes-version hard-codes Kubernetes version '1.36.0', which differs from kubernetes/version ('1.36.8')",
            ),
            (
                "runbook-hardcoded-matching",
                {
                    VERSION_FILE: "1.36.8\n",
                    WORKFLOW_FILE: clean_workflow,
                    RUNBOOK_FILE: "talosctl gen config --kubernetes-version 1.36.8\n",
                },
                "hard-codes Kubernetes version '1.36.8'; read kubernetes/version instead",
            ),
            (
                "invalid-version-file",
                {
                    VERSION_FILE: "v1.36.8\n",
                    WORKFLOW_FILE: clean_workflow,
                    RUNBOOK_FILE: clean_runbook,
                },
                "expected a single X.Y.Z Kubernetes version",
            ),
        ]

        for label, files, expected_msg in cases:
            fixture_dir = write_fixture(tmp_path / label, files)
            violations = check_repo(fixture_dir)
            if not any(expected_msg in v for v in violations):
                failures.append(
                    f"self-test '{label}' missing expected message '{expected_msg}': {violations}"
                )

    return failures


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Check that Kubernetes workflows and runbooks read kubernetes/version.",
    )
    parser.add_argument(
        "--root",
        type=pathlib.Path,
        default=None,
        help="Path to a repository root to scan (defaults to the current git repository).",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run built-in self-tests in temporary directories.",
    )
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    if args.self_test:
        failures = run_self_tests()
        if failures:
            for item in failures:
                print(item, file=sys.stderr)
            return 1
        print("Kubernetes version consistency self-tests passed.")
        return 0

    try:
        repo_root = resolve_repo_root(args.root)
    except subprocess.CalledProcessError as exc:
        print(f"git command failed: {exc}", file=sys.stderr)
        return 2

    violations = check_repo(repo_root)
    if violations:
        for violation in violations:
            print(violation, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
