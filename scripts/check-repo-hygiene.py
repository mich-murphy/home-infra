#!/usr/bin/env python3
"""Reject tracked agent working notes, fault write-ups, and machine-local absolute paths."""

from __future__ import annotations

import argparse
import fnmatch
import pathlib
import re
import subprocess
import sys
import tempfile

FORBIDDEN_PATH_SUBSTRINGS = (
    "scratchbook",
)
FORBIDDEN_DIR_NAMES = (
    "scratch",
    ".scratch",
    "scratchpad",
    "working-notes",
    "agent-notes",
)
FORBIDDEN_FILE_PATTERNS = (
    "task-brief.md",
    "run-ledger.md",
    "GARDEN_REPORT.md",
    "NOTES-agent*.md",
)
FAULT_WRITEUP_DIR_NAMES = (
    "faults",
)
CHECKER_REL_PATH = "scripts/check-repo-hygiene.py"
SELF_PATH = pathlib.Path(__file__).resolve()
LOCKFILE_NAMES = (
    "flake.lock",
    "package-lock.json",
)
LOCKFILE_SUFFIXES = (
    ".terraform.lock.hcl",
)

MACHINE_LOCAL_PATH = re.compile(
    r"(?<![A-Za-z0-9_.-])"
    r"(?:"
    r"/(?:Users|home)/(?!\.{1,2}/)[A-Za-z0-9._-]+/"
    r"|"
    r"[Cc]:\\+Users\\+(?!\.{1,2}\\)[A-Za-z0-9._-]+\\+"
    r")"
)

FAULT_WRITEUP_REF = re.compile(
    r"(?<![A-Za-z0-9_.-])faults/[A-Za-z0-9._/*+%~-]+\.md(?![A-Za-z0-9_-]|\.[A-Za-z0-9])",
    re.IGNORECASE,
)

WORKING_NOTE_FIX = "keep working notes out of git (delete the file or move it outside the repo)"
FAULT_WRITEUP_FIX = "fault write-ups do not belong in git; keep the failing test instead"
LOCAL_PATH_FIX = "use repo-relative paths instead of machine-local ones"


def is_lockfile(rel: str) -> bool:
    name = pathlib.PurePosixPath(rel).name
    return name in LOCKFILE_NAMES or name.endswith(LOCKFILE_SUFFIXES)


def check_path(rel: str) -> list[str]:
    parts = pathlib.PurePosixPath(rel).parts
    if not parts:
        return []
    dir_parts = parts[:-1]
    filename = parts[-1]

    for substring in FORBIDDEN_PATH_SUBSTRINGS:
        if any(substring in part.lower() for part in parts):
            return [f"{rel}: working-note path matches '{substring}'; {WORKING_NOTE_FIX}"]

    for part in dir_parts:
        if part.lower() in FORBIDDEN_DIR_NAMES:
            return [f"{rel}: file is inside working-note directory '{part}'; {WORKING_NOTE_FIX}"]
        if part.lower() in FAULT_WRITEUP_DIR_NAMES:
            return [f"{rel}: file is inside fault write-up directory '{part}'; {FAULT_WRITEUP_FIX}"]

    for pattern in FORBIDDEN_FILE_PATTERNS:
        if fnmatch.fnmatchcase(filename.lower(), pattern.lower()):
            return [f"{rel}: working-note filename matches '{pattern}'; {WORKING_NOTE_FIX}"]

    return []


def check_content(
    rel: str,
    content: str,
    *,
    check_fault_refs: bool | None = None,
) -> list[str]:
    if check_fault_refs is None:
        check_fault_refs = rel != CHECKER_REL_PATH
    violations: list[str] = []
    for lineno, line in enumerate(content.splitlines(), 1):
        for match in MACHINE_LOCAL_PATH.finditer(line):
            violations.append(
                f"{rel}:{lineno}: machine-local path '{match.group(0)}' found; {LOCAL_PATH_FIX}"
            )
        if check_fault_refs:
            for match in FAULT_WRITEUP_REF.finditer(line):
                violations.append(
                    f"{rel}:{lineno}: fault write-up reference '{match.group(0)}' found; {FAULT_WRITEUP_FIX}"
                )
    return violations


def resolve_repo_root(root: pathlib.Path | None) -> pathlib.Path:
    cmd = ["git"]
    if root is not None:
        cmd.extend(["-C", str(root)])
    cmd.extend(["rev-parse", "--show-toplevel"])
    output = subprocess.check_output(cmd, text=True).strip()
    return pathlib.Path(output)


def list_tracked_files(repo_root: pathlib.Path) -> list[str]:
    raw = subprocess.check_output(["git", "-C", str(repo_root), "ls-files", "-z"])
    return sorted(
        entry.decode("utf-8", errors="surrogateescape")
        for entry in raw.split(b"\x00")
        if entry
    )


def check_repo(repo_root: pathlib.Path) -> list[str]:
    violations: list[str] = []
    for rel in list_tracked_files(repo_root):
        full_path = repo_root / rel
        if not (full_path.exists() or full_path.is_symlink()):
            continue
        violations.extend(check_path(rel))
        if is_lockfile(rel) or full_path.is_symlink() or not full_path.is_file():
            continue
        try:
            content = full_path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        is_self = rel == CHECKER_REL_PATH or full_path.resolve() == SELF_PATH
        violations.extend(check_content(rel, content, check_fault_refs=not is_self))
    return violations


def init_test_repo(repo_dir: pathlib.Path, files: dict[str, str | bytes]) -> None:
    subprocess.run(
        ["git", "init", "--quiet", str(repo_dir)],
        check=True,
    )
    for rel, data in files.items():
        target = repo_dir / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(data, bytes):
            target.write_bytes(data)
        else:
            target.write_text(data, encoding="utf-8")
    subprocess.run(
        ["git", "-C", str(repo_dir), "add", "--all"],
        check=True,
    )
    subprocess.run(
        [
            "git",
            "-C",
            str(repo_dir),
            "-c",
            "user.name=Test User",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "--quiet",
            "-m",
            "fixture",
        ],
        check=True,
    )


def run_self_tests() -> list[str]:
    failures: list[str] = []
    macos_path = "/" + "Users" + "/alice/dev/repo"
    linux_path = "/" + "home" + "/bob/work/notes.txt"
    windows_path = "C:\\" + "Users" + "\\carol\\dev\\repo"

    with tempfile.TemporaryDirectory(prefix="repo-hygiene-test-") as tmp:
        tmp_path = pathlib.Path(tmp)

        dirty_repo = tmp_path / "dirty"
        init_test_repo(
            dirty_repo,
            {
                "docs/scratchbook/notes.md": "working note\n",
                "scratch/plan.md": "draft\n",
                "working-notes/log.md": "log\n",
                "task-brief.md": "brief\n",
                "NOTES-agent-01.md": "agent note\n",
                "faults/stale-report.md": "report\n",
                "docs/FAULTS/nested-report.md": "nested report\n",
                "docs/fault-links.md": (
                    "See [report](../../faults/storage-local-fallback.md).\n"
                    "Also FAULTS/nested/other.md.\n"
                ),
                "scripts/check-repo-hygiene.py": 'ref = "faults/self-test.md"\n',
                "docs/defaults-ref.md": "Inject deterministic faults; see defaults/main.md.\n",
                "docs/paths.md": (
                    f"macOS: {macos_path}\n"
                    f"Linux: {linux_path}\n"
                    f"Windows: {windows_path}\n"
                ),
                "ansible/users.yaml": (
                    'path: "/home/{{ username }}"\n'
                    'ssh: "/home/{{ username }}/.ssh"\n'
                ),
                "flake.lock": f'{{"path": "{macos_path}"}}\n',
                "tests/package-lock.json": f'{{"path": "{linux_path}"}}\n',
                "terraform/.terraform.lock.hcl": f'comment = "{windows_path}"\n',
                "assets/blob.bin": b"\xff\xfe\x00" + macos_path.encode("utf-8"),
            },
        )
        dirty_violations = check_repo(resolve_repo_root(dirty_repo))

        expected_hits = [
            ("scratchbook-path", "docs/scratchbook/notes.md: working-note path"),
            ("scratch-dir", "scratch/plan.md: file is inside working-note directory"),
            ("working-notes-dir", "working-notes/log.md: file is inside working-note directory"),
            ("task-brief-file", "task-brief.md: working-note filename"),
            ("notes-agent-glob", "NOTES-agent-01.md: working-note filename"),
            ("faults-top-dir", f"faults/stale-report.md: file is inside fault write-up directory 'faults'; {FAULT_WRITEUP_FIX}"),
            ("faults-nested-dir", f"docs/FAULTS/nested-report.md: file is inside fault write-up directory 'FAULTS'; {FAULT_WRITEUP_FIX}"),
            ("faults-link-ref", f"docs/fault-links.md:1: fault write-up reference 'faults/storage-local-fallback.md' found; {FAULT_WRITEUP_FIX}"),
            ("faults-case-ref", f"docs/fault-links.md:2: fault write-up reference 'FAULTS/nested/other.md' found; {FAULT_WRITEUP_FIX}"),
            ("macos-local-path", "docs/paths.md:1: machine-local path"),
            ("linux-local-path", "docs/paths.md:2: machine-local path"),
            ("windows-local-path", "docs/paths.md:3: machine-local path"),
        ]
        for label, needle in expected_hits:
            if not any(needle in v for v in dirty_violations):
                failures.append(f"self-test '{label}' missing expected violation '{needle}': {dirty_violations}")

        forbidden_hits = [
            ("ansible-template", "ansible/users.yaml"),
            ("flake-lock", "flake.lock"),
            ("package-lock", "tests/package-lock.json"),
            ("terraform-lock", "terraform/.terraform.lock.hcl"),
            ("binary-file", "assets/blob.bin"),
            ("checker-self-ref", "scripts/check-repo-hygiene.py"),
            ("defaults-and-prose", "docs/defaults-ref.md"),
        ]
        for label, prefix in forbidden_hits:
            if any(v.startswith(prefix) for v in dirty_violations):
                failures.append(f"self-test '{label}' unexpectedly flagged '{prefix}': {dirty_violations}")

        clean_repo = tmp_path / "clean"
        init_test_repo(
            clean_repo,
            {
                "README.md": "Use repo-relative paths like docs/guide.md.\n",
                "ansible/users.yaml": 'path: "/home/{{ username }}/.ssh"\n',
                "docs/url.md": "https://example.invalid/home/docs/\n",
                "docs/prose.md": "Inject deterministic faults; see defaults/main.md.\n",
            },
        )
        clean_violations = check_repo(resolve_repo_root(clean_repo))
        if clean_violations:
            failures.append(f"self-test 'clean-repo' unexpectedly failed: {clean_violations}")

    return failures


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Check tracked git files for working notes, fault write-ups, and machine-local absolute paths.",
    )
    parser.add_argument(
        "--root",
        type=pathlib.Path,
        default=None,
        help="Path to a git checkout to scan (defaults to the repo containing the current directory).",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run built-in self-tests in temporary git repositories.",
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
        print("Repository hygiene self-tests passed.")
        return 0

    try:
        repo_root = resolve_repo_root(args.root)
        violations = check_repo(repo_root)
    except subprocess.CalledProcessError as exc:
        print(f"git command failed: {exc}", file=sys.stderr)
        return 2

    if violations:
        for violation in violations:
            print(violation, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
