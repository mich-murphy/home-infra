#!/usr/bin/env python3
"""Enforce no-comments on non-ast-grep files, plus policy checks for TODOs and suppressions."""

from __future__ import annotations

import io
import pathlib
import re
import subprocess
import sys
import tokenize
from collections.abc import Iterator
from functools import cache
from itertools import chain

from tree_sitter import Node, Parser
from tree_sitter_language_pack import get_parser

BARE_URL_HASH = re.compile(r"^#\s*https?://\S+$")
BARE_URL_SLASH = re.compile(r"^//\s*https?://\S+$")
UNLINKED_TODO = re.compile(
    r"\b(" + "TO" + "DO|" + "FIX" + "ME|" + "XX" + r"X)\b(?![^\n]*(https?://\S+|#\d+))"
)
AST_GREP_SUPPRESSION = "ast-grep-" + "ignore"

NON_AST_EXACT = {
    ".gitignore",
    "prek.toml",
    "ansible/.ansible-lint",
    "ansible/roles/common/files/redact-cloud-init-tailscale-keys",
}
NON_AST_SUFFIXES = (".tf", ".tftpl", ".ini", ".cfg", ".toml")


def is_bare_url_comment(text: str, *, allow_slash: bool = False) -> bool:
    stripped = text.strip()
    if BARE_URL_HASH.match(stripped):
        return True
    if allow_slash and BARE_URL_SLASH.match(stripped):
        return True
    return False


STRUCTURED_COMMENT_RULES = {
    "hcl": ("Terraform/HCL", "encode the constraint or move to CONTRIBUTING.md"),
    "json": ("JSONC", "delete the comment"),
    "toml": ("TOML", "encode the constraint or delete the comment"),
    "yaml": ("YAML", "encode the constraint or delete the comment"),
}


@cache
def comment_parser(language: str) -> Parser:
    return get_parser(language)


def comment_regions(root: Node, recover_blocks: bool) -> Iterator[Node]:
    stack = [root]
    while stack:
        node = stack.pop()
        if node.type == "comment" or (
            recover_blocks and node.type in ("string", "string_content", "template_literal")
        ):
            yield node
        else:
            stack.extend(reversed(node.named_children))


def structured_comments(content: str, language: str) -> Iterator[tuple[int, str]]:
    """Check for missed block openers in malformed HCL/JSONC, but not inside parsed literals."""
    source = content.encode("utf-8")
    root = comment_parser(language).parse(source).root_node
    recover_blocks = root.has_error and language in ("hcl", "json")
    offset = 0
    for node in chain(comment_regions(root, recover_blocks), (None,)):
        start = len(source) if node is None else node.start_byte
        if recover_blocks:
            while (opener := source.find(b"/*", offset, start)) != -1:
                close = source.find(b"*/", opener + 2)
                offset = len(source) if close == -1 else close + 2
                yield source.count(b"\n", 0, opener) + 1, source[opener:offset].decode("utf-8")
        if node is not None:
            if node.type == "comment" and start >= offset:
                yield node.start_point.row + 1, source[start:node.end_byte].decode("utf-8")
            offset = max(offset, node.end_byte)


def scan_structured_comments(path: str, content: str, language: str) -> list[str]:
    label, advice = STRUCTURED_COMMENT_RULES[language]
    errors: list[str] = []
    for line, comment in structured_comments(content, language):
        if comment.startswith("/*"):
            errors.append(f"{path}:{line}: block comment rejected in {label}; {advice}")
        elif not is_bare_url_comment(comment, allow_slash=language in ("hcl", "json")):
            errors.append(
                f"{path}:{line}: comment rejected in {label}; {advice} (only bare http(s) URLs are allowed)"
            )
    return errors


def scan_tftpl(path: str, content: str) -> list[str]:
    errors: list[str] = []
    for idx, raw_line in enumerate(content.splitlines(), 1):
        stripped = raw_line.strip()
        if idx == 1 and stripped == "#cloud-config":
            continue
        if stripped.startswith("#") and not is_bare_url_comment(stripped):
            errors.append(
                f"{path}:{idx}: comment rejected in cloud-init template; encode the constraint in tests/terraform-cloud-init.sh or delete it (only #cloud-config on line 1 and bare http(s) URLs are allowed)"
            )
    return errors


def scan_ini_or_gitignore(path: str, content: str, *, allow_semicolon: bool) -> list[str]:
    errors: list[str] = []
    for idx, raw_line in enumerate(content.splitlines(), 1):
        stripped = raw_line.strip()
        if stripped.startswith("#"):
            if not is_bare_url_comment(stripped):
                errors.append(
                    f"{path}:{idx}: comment rejected; delete the comment (only bare http(s) URLs are allowed)"
                )
        elif allow_semicolon and stripped.startswith(";"):
            errors.append(
                f"{path}:{idx}: comment rejected; delete the comment (only bare http(s) URLs are allowed)"
            )
    return errors


def scan_python(path: str, content: str) -> list[str]:
    errors: list[str] = []
    for tok in tokenize.generate_tokens(io.StringIO(content).readline):
        if tok.type != tokenize.COMMENT:
            continue
        text = tok.string
        lineno = tok.start[0]
        if lineno == 1 and text.startswith("#!"):
            continue
        if is_bare_url_comment(text):
            continue
        errors.append(
            f"{path}:{lineno}: comment rejected in Python; encode the constraint or delete the comment (only line-1 shebang and bare http(s) URLs are allowed)"
        )
    return errors


def check_non_ast_file(path: str, content: str) -> list[str]:
    p = pathlib.Path(path)
    if p.suffix == ".tf":
        return scan_structured_comments(path, content, "hcl")
    if p.suffix == ".tftpl":
        return scan_tftpl(path, content)
    if p.suffix == ".toml":
        return scan_structured_comments(path, content, "toml")
    if p.name == ".ansible-lint":
        return scan_structured_comments(path, content, "yaml")
    if p.suffix in (".ini", ".cfg"):
        return scan_ini_or_gitignore(path, content, allow_semicolon=True)
    if p.name == ".gitignore":
        return scan_ini_or_gitignore(path, content, allow_semicolon=False)
    if path.startswith(".vscode/") and p.suffix == ".json":
        return scan_structured_comments(path, content, "json")
    if content.startswith("#!") and "python" in content.splitlines()[0]:
        return scan_python(path, content)
    return []


def check_todo_and_suppressions(path: str, content: str) -> list[str]:
    errors: list[str] = []
    skip_todo = (
        path.startswith("config/ast-grep/tests/")
        or path in ("scripts/check-comments.py", "prek.toml")
    )
    skip_ignore = (
        path.startswith("config/ast-grep/")
        or path in ("scripts/check-comments.py", "prek.toml")
    )
    for idx, line in enumerate(content.splitlines(), 1):
        if not skip_todo and UNLINKED_TODO.search(line):
            errors.append(
                f"{path}:{idx}: TODO/FIXME/XXX without an issue link; add an https:// issue URL or #<number>, or remove it"
            )
        if not skip_ignore and AST_GREP_SUPPRESSION in line:
            errors.append(
                f"{path}:{idx}: {AST_GREP_SUPPRESSION} suppression is forbidden; fix or encode the constraint instead"
            )
    return errors


def is_non_ast_target(path: str) -> bool:
    if path.endswith(".terraform.lock.hcl"):
        return False
    if path in NON_AST_EXACT:
        return True
    if path.startswith(".vscode/") and path.endswith(".json"):
        return True
    return path.endswith(NON_AST_SUFFIXES)


def run_self_tests() -> list[str]:
    failures: list[str] = []

    def expect_fail(name: str, errs: list[str], substr: str) -> None:
        if not errs:
            failures.append(f"self-test '{name}' unexpectedly passed")
        elif not any(substr in e for e in errs):
            failures.append(f"self-test '{name}' failed without '{substr}': {errs}")

    def expect_pass(name: str, errs: list[str]) -> None:
        if errs:
            failures.append(f"self-test '{name}' unexpectedly failed: {errs}")

    expect_fail("tf-hash", check_non_ast_file("a.tf", "# prose\nresource \"x\" \"y\" {}\n"), "Terraform/HCL")
    expect_fail("tf-slash", check_non_ast_file("a.tf", "// prose\nresource \"x\" \"y\" {}\n"), "Terraform/HCL")
    expect_fail("tf-block", check_non_ast_file("a.tf", "/* block */\nresource \"x\" \"y\" {}\n"), "block comment")
    expect_fail("tf-unclosed-block", check_non_ast_file("a.tf", "locals { value = 1 + /* unclosed\n"), "block comment")
    expect_pass(
        "tf-valid",
        check_non_ast_file(
            "a.tf",
            '# https://example.com/issue/1\n'
            '// https://example.com/issue/2\n'
            'locals {\n  url = "https://example.com/#frag"\n  doc = <<-EOF\n    # inside heredoc\n  EOF\n}\n',
        ),
    )

    expect_fail("tftpl-comment", check_non_ast_file("a.tftpl", "#cloud-config\n# prose\nhostname: x\n"), "cloud-init template")
    expect_pass("tftpl-valid", check_non_ast_file("a.tftpl", "#cloud-config\n# https://example.com\nhostname: x\n"))

    expect_fail("toml-comment", check_non_ast_file("prek.toml", "# prose\na = 1\n"), "TOML")
    expect_pass("toml-hash-in-string", check_non_ast_file("prek.toml", 'entry = "nix shell .#actionlint"\n'))

    expect_fail("ini-hash", check_non_ast_file("a.ini", "# prose\nVocab = X\n"), "comment rejected")
    expect_fail("ini-semi", check_non_ast_file("ansible/ansible.cfg", "; prose\n[defaults]\n"), "comment rejected")
    expect_fail("gitignore-comment", check_non_ast_file(".gitignore", "# macOS\n.DS_Store\n"), "comment rejected")
    expect_fail("jsonc-comment", check_non_ast_file(".vscode/settings.json", '{\n  // note\n  "a": 1\n}\n'), "JSONC")
    expect_pass("jsonc-url-string", check_non_ast_file(".vscode/settings.json", '{\n  "u": "https://example.com"\n}\n'))
    expect_pass("jsonc-trailing-comma", check_non_ast_file(".vscode/settings.json", '{"a": "/* literal",}\n'))
    expect_fail("jsonc-unclosed-block", check_non_ast_file(".vscode/settings.json", '{"a": ??? /* unclosed\n'), "block comment")
    expect_fail("ansible-lint-comment", check_non_ast_file("ansible/.ansible-lint", "skip_list:\n  - x # reason\n"), "YAML")
    expect_fail(
        "extless-py-comment",
        check_non_ast_file("ansible/roles/common/files/redact-cloud-init-tailscale-keys", "#!/usr/bin/python3\n# prose\nx = 1\n"),
        "Python",
    )
    expect_pass(
        "extless-py-valid",
        check_non_ast_file(
            "ansible/roles/common/files/redact-cloud-init-tailscale-keys",
            '#!/usr/bin/python3\n"""docstring with # hash"""\n# https://example.com\nx = "# not comment"\n',
        ),
    )

    todo_word = "TO" + "DO"
    fixme_word = "FIX" + "ME"
    expect_fail("unlinked-todo", check_todo_and_suppressions("README.md", f"{todo_word}: fix later\n"), "without an issue link")
    expect_fail("unlinked-fixme", check_todo_and_suppressions("a.yaml", f"desc: {fixme_word} broken\n"), "without an issue link")
    expect_pass("linked-todo-url", check_todo_and_suppressions("README.md", f"{todo_word}(https://github.com/org/repo/issues/1): fix\n"))
    expect_pass("linked-todo-num", check_todo_and_suppressions("README.md", f"{todo_word}(#42): fix\n"))
    expect_fail("suppression-directive", check_todo_and_suppressions("a.yaml", f"# {AST_GREP_SUPPRESSION}\na: 1\n"), "forbidden")

    return failures


def main(argv: list[str]) -> int:
    if argv == ["--self-test"]:
        failures = run_self_tests()
        if failures:
            for item in failures:
                print(item, file=sys.stderr)
            return 1
        print("Non-AST comment, TODO, and suppression self-tests passed.")
        return 0

    if argv == ["--all"]:
        tracked = subprocess.check_output(["git", "ls-files"], text=True).splitlines()
        errors: list[str] = []
        for rel in sorted(tracked):
            if rel in ("flake.lock", "LICENSE", "ansible/group_vars/secrets.yaml") or rel.endswith(".terraform.lock.hcl"):
                continue
            p = pathlib.Path(rel)
            if not p.is_file():
                continue
            try:
                content = p.read_text(encoding="utf-8")
            except UnicodeDecodeError:
                continue
            if is_non_ast_target(rel):
                errors.extend(check_non_ast_file(rel, content))
            errors.extend(check_todo_and_suppressions(rel, content))
    elif argv:
        errors = []
        for rel in argv:
            p = pathlib.Path(rel)
            if not p.is_file():
                continue
            content = p.read_text(encoding="utf-8")
            errors.extend(check_non_ast_file(rel, content))
    else:
        print("Usage: scripts/check-comments.py [--self-test | --all | FILE...]", file=sys.stderr)
        return 2

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
