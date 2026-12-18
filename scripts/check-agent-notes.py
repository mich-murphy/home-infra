#!/usr/bin/env python3
"""Reject dated reminders in agent instruction files."""

from __future__ import annotations

import argparse
import pathlib
import re
import subprocess
import sys
import tempfile

AGENT_BASENAMES = frozenset({"AGENTS.md", "CLAUDE.md", "GEMINI.md"})
AGENT_PREFIXES = (".agents/", ".cursor/rules/")
AGENT_EXACT_PATHS = frozenset({".github/copilot-instructions.md"})

ERROR_TEMPLATE = (
    "{path}:{line}: dated reminder in agent instructions; "
    "move it to a GitHub issue and link the issue instead"
)

YEAR_PAT = r"(?:19|20|21)\d{2}"
MONTH_PAT = (
    r"(?:January|February|March|April|May|June|July|August|September|October|"
    r"November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sept|Sep|Oct|Nov|Dec)\.?"
)
DAY_PAT = r"(?:3[01]|[12]\d|0?[1-9])(?:st|nd|rd|th)?"
ISO_DATE_PAT = rf"\b{YEAR_PAT}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01])\b"
WRITTEN_DATE_PAT = (
    rf"\b(?:{DAY_PAT}\s+{MONTH_PAT}\s+{YEAR_PAT}"
    rf"|{MONTH_PAT}\s+{DAY_PAT},?\s+{YEAR_PAT}"
    rf"|{MONTH_PAT}\s+{YEAR_PAT})\b"
)
DATE_PAT = rf"(?:{ISO_DATE_PAT}|{WRITTEN_DATE_PAT})"
DATE_RE = re.compile(DATE_PAT, re.IGNORECASE)

TODO_WORD = "TO" + "DO"
FIXME_WORD = "FIX" + "ME"
TODO_FIXME_RE = re.compile(rf"\b(?:{TODO_WORD}|{FIXME_WORD})\b", re.IGNORECASE)

TEMPORAL_CUE_DATE_RE = re.compile(
    rf"\b(?:on\s+or\s+after|after|before|by|due(?:\s+(?:by|on))?|until)\b"
    rf"(?:\s+(?:the(?:\s+(?:end|start|beginning)\s+of)?|at\s+least|around|about))?"
    rf"[\s:(]+{DATE_PAT}",
    re.IGNORECASE,
)

REMINDER_CUE_RE = re.compile(
    r"\b(?:on\s+or\s+after|due|reminder|remind|check\s+whether|follow[- ]up)\b",
    re.IGNORECASE,
)

LIST_ITEM_RE = re.compile(r"^([ \t]*)(?:[-*+]|\d+[.)])\s+")
HEADING_RE = re.compile(r"^[ \t]*#{1,6}(?:\s|$)")
FENCE_RE = re.compile(r"^[ \t]*(?:`{3,}|~{3,})")


def is_agent_instruction_file(rel: str) -> bool:
    normalized = rel.replace("\\", "/")
    if normalized in AGENT_EXACT_PATHS or normalized.startswith(AGENT_PREFIXES):
        return True
    return pathlib.PurePosixPath(normalized).name in AGENT_BASENAMES


def is_dated_reminder(text: str) -> bool:
    if not DATE_RE.search(text):
        return False
    if TODO_FIXME_RE.search(text):
        return True
    if TEMPORAL_CUE_DATE_RE.search(text):
        return True
    return bool(REMINDER_CUE_RE.search(text))


def leading_indent(line: str) -> int:
    expanded = line.expandtabs(4)
    return len(expanded) - len(expanded.lstrip(" "))


def next_non_blank(lines: list[str], start_idx: int) -> str | None:
    for idx in range(start_idx, len(lines)):
        if lines[idx].strip():
            return lines[idx]
    return None


def scan_content(rel: str, content: str) -> list[str]:
    errors: list[str] = []
    lines = content.splitlines()

    item_start: int | None = None
    item_indent: int = 0
    item_lines: list[str] = []
    para_lines: list[tuple[int, str]] = []

    def flush_item() -> None:
        nonlocal item_start, item_lines
        if item_start is not None:
            joined = " ".join(part.strip() for part in item_lines if part.strip())
            if is_dated_reminder(joined):
                errors.append(ERROR_TEMPLATE.format(path=rel, line=item_start))
            item_start = None
            item_lines = []

    def flush_paragraph() -> None:
        nonlocal para_lines
        if not para_lines:
            return
        matched_single = False
        for lineno, text in para_lines:
            if is_dated_reminder(text):
                errors.append(ERROR_TEMPLATE.format(path=rel, line=lineno))
                matched_single = True
        if not matched_single and len(para_lines) > 1:
            joined = " ".join(text.strip() for _, text in para_lines if text.strip())
            if is_dated_reminder(joined):
                errors.append(ERROR_TEMPLATE.format(path=rel, line=para_lines[0][0]))
        para_lines = []

    for idx, line in enumerate(lines):
        lineno = idx + 1
        stripped = line.strip()

        if not stripped:
            flush_paragraph()
            if item_start is not None:
                upcoming = next_non_blank(lines, idx + 1)
                if (
                    upcoming is None
                    or LIST_ITEM_RE.match(upcoming)
                    or HEADING_RE.match(upcoming)
                    or FENCE_RE.match(upcoming)
                    or leading_indent(upcoming) <= item_indent
                ):
                    flush_item()
            continue

        list_match = LIST_ITEM_RE.match(line)
        if list_match:
            flush_paragraph()
            flush_item()
            item_start = lineno
            item_indent = len(list_match.group(1).expandtabs(4))
            item_lines = [line]
            continue

        if HEADING_RE.match(line) or FENCE_RE.match(line):
            flush_paragraph()
            flush_item()
            if is_dated_reminder(line):
                errors.append(ERROR_TEMPLATE.format(path=rel, line=lineno))
            continue

        if item_start is not None:
            item_lines.append(line)
        else:
            para_lines.append((lineno, line))

    flush_paragraph()
    flush_item()
    return errors


def list_tracked_files(root: pathlib.Path) -> list[str]:
    output = subprocess.check_output(
        ["git", "-C", str(root), "ls-files", "-z"],
        text=True,
    )
    return [entry for entry in output.split("\0") if entry]


def check_repo(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    for rel in sorted(list_tracked_files(root)):
        if not is_agent_instruction_file(rel):
            continue
        file_path = root / rel
        if not file_path.is_file():
            continue
        try:
            content = file_path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        errors.extend(scan_content(rel, content))
    return errors


FIXTURE_086541C = """\
# Agent notes

- On or after 2026-12-14, check whether TrueNAS 25.10.9 (or 27.0.0) has been
  released to fix CVE-2026-99362 (NFS2ROOT) and CVE-2026-123007 /
  CVE-2026-123633 (nginx2root). Check the Goldeye release manifest at
  `https://update.sys.truenas.net/scale/TrueNAS-SCALE-Goldeye/manifest.json`
  and the [TrueNAS NFS2ROOT impact statement](https://security.truenas.com/scale/impact-statements/cve-2026-99362-nfs2root/).
  1. Keep the existing NFSv4.2 mounts on the Docker host and Proxmox; don't
     switch them to NFSv3.
  2. Once TrueNAS 25.10.9 (or a later fixed release) is available, prompt the
     user to upgrade TrueNAS from 25.04 and reboot it.
  3. After the upgrade is confirmed, update `docs/truenas-storage.md` with the
     new TrueNAS version.
  4. Clean up this check once the TrueNAS update has been applied: remove this
     note from `AGENTS.md`, and delete `AGENTS.md` if no other notes remain.
- On or after 2027-01-01, check whether Nextcloud has published the CVEs fixed
  by its December 2026 maintenance releases (35.0.4, 34.0.7, 33.0.12).
  Nextcloud publishes CVEs about 3 weeks after a release; see the
  [changelog](https://nextcloud.com/changelog/) and the
  [server security advisories](https://github.com/nextcloud/security-advisories/security/advisories).
  1. Confirm the fixed version of each advisory against the image pinned in
     `docker/nextcloud/compose.yml` (`35.0.4-apache` as of 2026-12-13).
  2. If an advisory needs a later 35.0.x, switch both `nextcloud` and
     `nextcloud-cron` to the latest fixed official `nextcloud:<version>-apache`
     image, pinned by tag plus the multi-arch index digest.
  3. Clean up this check once the pinned image fixes every published advisory:
     remove this note, and delete `AGENTS.md` if no other notes remain.
"""

FIXTURE_A18F3A14 = """\
# Agent notes

- On or after 2026-12-14, check whether TrueNAS 25.10.9 (or 27.0.0) has been
  released to fix CVE-2026-99362 (NFS2ROOT) and CVE-2026-123007 /
  CVE-2026-123633 (nginx2root). Check the Goldeye release manifest at
  `https://update.sys.truenas.net/scale/TrueNAS-SCALE-Goldeye/manifest.json`
  and the [TrueNAS NFS2ROOT impact statement](https://security.truenas.com/scale/impact-statements/cve-2026-99362-nfs2root/).
  1. Keep the existing NFSv4.2 mounts on the Docker host and Proxmox; don't
     switch them to NFSv3.
  2. Once TrueNAS 25.10.9 (or a later fixed release) is available, prompt the
     user to upgrade TrueNAS from 25.04 and reboot it.
  3. After the upgrade is confirmed, update `docs/truenas-storage.md` with the
     new TrueNAS version and delete this note. If it's the last note, delete
     this file.
"""


def run_repo_case(
    files: dict[str, str],
    *,
    untracked: dict[str, str] | None = None,
) -> list[str]:
    with tempfile.TemporaryDirectory() as tmp:
        repo = pathlib.Path(tmp)
        subprocess.run(
            ["git", "init", "-q", str(repo)],
            check=True,
        )
        for rel, body in files.items():
            target = repo / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(body, encoding="utf-8")
        if files:
            subprocess.run(
                ["git", "-C", str(repo), "add", "--", *files.keys()],
                check=True,
            )
        for rel, body in (untracked or {}).items():
            target = repo / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(body, encoding="utf-8")
        return check_repo(repo)


def run_self_tests() -> list[str]:
    failures: list[str] = []

    def expect_fail(name: str, errs: list[str], expected_prefixes: list[str]) -> None:
        if not errs:
            failures.append(f"self-test '{name}' unexpectedly passed")
            return
        for prefix in expected_prefixes:
            if not any(err.startswith(prefix) for err in errs):
                failures.append(
                    f"self-test '{name}' missing expected error '{prefix}': {errs}"
                )

    def expect_pass(name: str, errs: list[str]) -> None:
        if errs:
            failures.append(f"self-test '{name}' unexpectedly failed: {errs}")

    expect_fail(
        "historical-086541c",
        run_repo_case({"AGENTS.md": FIXTURE_086541C}),
        [
            ERROR_TEMPLATE.format(path="AGENTS.md", line=3),
            ERROR_TEMPLATE.format(path="AGENTS.md", line=16),
        ],
    )
    expect_fail(
        "historical-a18f3a14",
        run_repo_case({"AGENTS.md": FIXTURE_A18F3A14}),
        [ERROR_TEMPLATE.format(path="AGENTS.md", line=3)],
    )
    expect_fail(
        "dated-todo",
        run_repo_case({"AGENTS.md": f"# Notes\n\n{TODO_WORD}(2027-01-01): remove legacy rule\n"}),
        [ERROR_TEMPLATE.format(path="AGENTS.md", line=3)],
    )
    expect_fail(
        "dated-fixme-written",
        run_repo_case({"CLAUDE.md": f"- {FIXME_WORD} before 1 January 2027\n"}),
        [ERROR_TEMPLATE.format(path="CLAUDE.md", line=1)],
    )
    expect_fail(
        "multiline-bullet-continuation",
        run_repo_case(
            {
                ".agents/notes.md": (
                    "# Instructions\n\n"
                    "- Follow up on upstream advisory\n"
                    "  for the January 1, 2027 release.\n"
                )
            }
        ),
        [ERROR_TEMPLATE.format(path=".agents/notes.md", line=3)],
    )
    expect_fail(
        "written-month-year-by-cue",
        run_repo_case(
            {
                ".github/copilot-instructions.md": (
                    "- Migrate storage driver by Jan 2027.\n"
                ),
                ".cursor/rules/infra.mdc": (
                    "Keep fallback enabled until 1 January 2027.\n"
                ),
                "nested/GEMINI.md": (
                    "Reminder: review firewall rules on January 1, 2027.\n"
                ),
            }
        ),
        [
            ERROR_TEMPLATE.format(path=".github/copilot-instructions.md", line=1),
            ERROR_TEMPLATE.format(path=".cursor/rules/infra.mdc", line=1),
            ERROR_TEMPLATE.format(path="nested/GEMINI.md", line=1),
        ],
    )
    expect_pass(
        "plain-agents-md",
        run_repo_case(
            {
                "AGENTS.md": (
                    "# Agent instructions\n\n"
                    "- Run tests before committing changes.\n"
                    "- Check whether Docker Compose files render cleanly.\n"
                    "- Follow up with the user if a secret is missing.\n"
                    "- Images are pinned by digest.\n"
                )
            }
        ),
    )
    expect_pass(
        "dated-line-in-readme",
        run_repo_case(
            {
                "README.md": (
                    "# Homelab\n\n"
                    "On or after 2027-01-01, check whether the release shipped.\n"
                    f"{TODO_WORD}(2027-01-01): example outside agent files.\n"
                )
            }
        ),
    )
    expect_pass("empty-repo", run_repo_case({}))
    expect_pass(
        "untracked-agent-file-ignored",
        run_repo_case(
            {"README.md": "# Repo\n"},
            untracked={"AGENTS.md": "On or after 2027-01-01, check upstream.\n"},
        ),
    )

    return failures


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        description="Reject dated reminders in agent instruction files."
    )
    parser.add_argument(
        "--root",
        type=pathlib.Path,
        default=pathlib.Path("."),
        help="Repository root directory (default: current directory).",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run built-in self-tests in temporary git repositories.",
    )
    args = parser.parse_args(argv)

    if args.self_test:
        failures = run_self_tests()
        if failures:
            for item in failures:
                print(item, file=sys.stderr)
            return 1
        print("Agent instruction dated-reminder self-tests passed.")
        return 0

    errors = check_repo(args.root)
    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
