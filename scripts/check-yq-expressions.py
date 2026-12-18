#!/usr/bin/env python3
"""Validate yq-go expressions inside tracked shell scripts."""

from __future__ import annotations

import argparse
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass

SHELL_SHEBANG_RE = re.compile(r"^#!.*\b(?:ba|da|k|z)?sh\b")
ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
SHELL_VAR_ONLY_RE = re.compile(
    r"^\$(?:\{[A-Za-z_][A-Za-z0-9_]*[^}]*\}|[A-Za-z_][A-Za-z0-9_]*|[0-9@*#?$!-])$"
)
YQ_LINE_COL_RE = re.compile(r"^(?:Error:\s*)?(\d+):(\d+):\s*")
PARSE_ERROR_RE = re.compile(
    r"(?:lexer:|bad expression|expects \d+ args|missing close bracket|"
    r"could not find matching|without matching opening bracket|"
    r"unexpected token|cannot parse|invalid input text)",
    re.IGNORECASE,
)
FALLBACK_IF_THEN_RE = re.compile(r"\bif\b[\s\S]*?\bthen\b")
YAML_TAG_STR_RE = re.compile(r'^(?:"(!![A-Za-z0-9_/-]+)"|\'(!![A-Za-z0-9_/-]+)\')')

COMMAND_PREFIX_KEYWORDS = frozenset(
    {"if", "then", "elif", "else", "do", "while", "until", "!", "time", "coproc", "{", "}"}
)
YQ_SUBCOMMANDS = frozenset({"eval", "e", "eval-all", "ea"})
YQ_IGNORED_SUBCOMMANDS = frozenset({"shell-completion", "completion", "help"})
YQ_SHORT_VALUE_FLAGS = frozenset({"f", "I", "p", "o", "s"})
YQ_LONG_VALUE_FLAGS = frozenset(
    {
        "--expression",
        "--from-file",
        "--front-matter",
        "--indent",
        "--input-format",
        "--output-format",
        "--split-exp",
        "--split-exp-file",
        "--csv-separator",
        "--lua-prefix",
        "--lua-suffix",
        "--properties-separator",
        "--shell-key-separator",
        "--xml-attribute-prefix",
        "--xml-content-name",
        "--xml-directive-name",
        "--xml-proc-inst-prefix",
    }
)
FILE_LIKE_SUFFIXES = (".yml", ".yaml", ".json", ".toml", ".xml", ".ini", ".csv", ".tsv", ".hcl")

MULTI_CHAR_OPS = (";;&", ";;", ";&", "||", "&&", "|&", "<(", ">(", "$(")
MULTI_CHAR_REDIRS = ("<<<", "&>>", ">>", ">&", "<&", "<>", "&>")
SINGLE_CHAR_OPS = frozenset({";", "|", "&", "(", ")", "`"})
SINGLE_CHAR_REDIRS = frozenset({"<", ">"})
WORD_BREAK_CHARS = frozenset({" ", "\t", "\r", "\n", ";", "|", "&", "<", ">", "(", ")", "`"})


@dataclass(frozen=True)
class Token:
    kind: str
    value: str
    raw: str
    line: int
    quoted: bool = False
    has_shell_var: bool = False


@dataclass(frozen=True)
class YqInvocation:
    expression: str
    line: int
    quoted: bool


def clean_git_env() -> dict[str, str]:
    return {
        key: val
        for key, val in os.environ.items()
        if key not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")
    }


def detect_yq_go() -> str | None:
    yq_path = shutil.which("yq")
    if not yq_path:
        return None
    proc = subprocess.run(
        [yq_path, "--version"],
        capture_output=True,
        text=True,
        check=False,
    )
    output = f"{proc.stdout}\n{proc.stderr}"
    if proc.returncode == 0 and "mikefarah" in output:
        return yq_path
    return None


def skip_heredoc_bodies(
    source: str, idx: int, line: int, pending: list[tuple[str, bool]]
) -> tuple[int, int]:
    n = len(source)
    for delim, strip_tabs in pending:
        while idx < n:
            nl = source.find("\n", idx)
            if nl == -1:
                body_line = source[idx:]
                idx = n
            else:
                body_line = source[idx:nl]
                idx = nl + 1
                line += 1
            candidate = body_line.rstrip("\r")
            if strip_tabs:
                candidate = candidate.lstrip("\t")
            if candidate == delim:
                break
    return idx, line


def read_heredoc_delimiter(source: str, idx: int, line: int) -> tuple[str, int, int]:
    n = len(source)
    while idx < n and source[idx] in (" ", "\t"):
        idx += 1
    parts: list[str] = []
    while idx < n and source[idx] not in WORD_BREAK_CHARS:
        ch = source[idx]
        if ch == "'":
            idx += 1
            while idx < n and source[idx] != "'":
                if source[idx] == "\n":
                    line += 1
                parts.append(source[idx])
                idx += 1
            if idx < n:
                idx += 1
        elif ch == '"':
            idx += 1
            while idx < n and source[idx] != '"':
                if source[idx] == "\\" and idx + 1 < n:
                    if source[idx + 1] == "\n":
                        line += 1
                        idx += 2
                        continue
                    parts.append(source[idx + 1])
                    idx += 2
                    continue
                if source[idx] == "\n":
                    line += 1
                parts.append(source[idx])
                idx += 1
            if idx < n:
                idx += 1
        elif ch == "\\" and idx + 1 < n:
            if source[idx + 1] == "\n":
                line += 1
                idx += 2
                continue
            parts.append(source[idx + 1])
            idx += 2
        else:
            parts.append(ch)
            idx += 1
    return "".join(parts), idx, line


def find_matching_cmdsub_end(source: str, idx: int) -> int:
    n = len(source)
    depth = 1
    while idx < n and depth > 0:
        ch = source[idx]
        if ch == "\\":
            idx += 2
            continue
        if ch == "'":
            idx += 1
            while idx < n and source[idx] != "'":
                idx += 1
            if idx < n:
                idx += 1
            continue
        if ch == '"':
            idx += 1
            while idx < n and source[idx] != '"':
                if source[idx] == "\\":
                    idx += 2
                    continue
                if source[idx : idx + 2] == "$(":
                    idx = find_matching_cmdsub_end(source, idx + 2)
                    continue
                idx += 1
            if idx < n:
                idx += 1
            continue
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return idx + 1
        idx += 1
    return n


def tokenize_shell(source: str, base_line: int = 1) -> tuple[list[Token], list[tuple[str, int]]]:
    tokens: list[Token] = []
    nested_snippets: list[tuple[str, int]] = []
    pending_heredocs: list[tuple[str, bool]] = []
    n = len(source)
    idx = 0
    line = base_line

    while idx < n:
        ch = source[idx]
        if ch in (" ", "\t", "\r"):
            idx += 1
            continue
        if ch == "\\" and idx + 1 < n and source[idx + 1] == "\n":
            idx += 2
            line += 1
            continue
        if ch == "\n":
            tokens.append(Token("NEWLINE", "\n", "\n", line))
            idx += 1
            line += 1
            if pending_heredocs:
                idx, line = skip_heredoc_bodies(source, idx, line, pending_heredocs)
                pending_heredocs.clear()
            continue
        if ch == "#":
            while idx < n and source[idx] != "\n":
                idx += 1
            continue

        if source[idx : idx + 3] == "<<<":
            tokens.append(Token("REDIR", "<<<", "<<<", line))
            idx += 3
            continue
        if source[idx : idx + 2] == "<<":
            strip_tabs = idx + 2 < n and source[idx + 2] == "-"
            idx += 3 if strip_tabs else 2
            delim, idx, line = read_heredoc_delimiter(source, idx, line)
            if delim:
                pending_heredocs.append((delim, strip_tabs))
            continue

        matched_op = next((op for op in MULTI_CHAR_OPS if source.startswith(op, idx)), None)
        if matched_op is not None:
            tokens.append(Token("OP", matched_op, matched_op, line))
            idx += len(matched_op)
            continue

        matched_redir = next((r for r in MULTI_CHAR_REDIRS if source.startswith(r, idx)), None)
        if matched_redir is not None:
            tokens.append(Token("REDIR", matched_redir, matched_redir, line))
            idx += len(matched_redir)
            continue

        if ch in SINGLE_CHAR_OPS:
            tokens.append(Token("OP", ch, ch, line))
            idx += 1
            continue
        if ch in SINGLE_CHAR_REDIRS:
            tokens.append(Token("REDIR", ch, ch, line))
            idx += 1
            continue

        if ch.isdigit():
            digit_end = idx
            while digit_end < n and source[digit_end].isdigit():
                digit_end += 1
            if digit_end < n and source[digit_end] in ("<", ">"):
                if source[digit_end : digit_end + 3] == "<<<":
                    raw = source[idx : digit_end + 3]
                    tokens.append(Token("REDIR", raw, raw, line))
                    idx = digit_end + 3
                    continue
                if source[digit_end : digit_end + 2] == "<<":
                    strip_tabs = digit_end + 2 < n and source[digit_end + 2] == "-"
                    idx = digit_end + (3 if strip_tabs else 2)
                    delim, idx, line = read_heredoc_delimiter(source, idx, line)
                    if delim:
                        pending_heredocs.append((delim, strip_tabs))
                    continue
                redir_op = next(
                    (r for r in MULTI_CHAR_REDIRS if source.startswith(r, digit_end)),
                    source[digit_end],
                )
                raw = source[idx : digit_end + len(redir_op)]
                tokens.append(Token("REDIR", raw, raw, line))
                idx = digit_end + len(redir_op)
                continue

        word_start = idx
        word_line = line
        parts: list[str] = []
        quoted = False
        has_shell_var = False

        while idx < n:
            ch = source[idx]
            if ch in WORD_BREAK_CHARS:
                break
            if source[idx : idx + 2] == "$(":
                break
            if ch == "'":
                quoted = True
                idx += 1
                while idx < n and source[idx] != "'":
                    if source[idx] == "\n":
                        line += 1
                    parts.append(source[idx])
                    idx += 1
                if idx < n:
                    idx += 1
                continue
            if ch == "$" and idx + 1 < n and source[idx + 1] == "'":
                quoted = True
                idx += 2
                while idx < n and source[idx] != "'":
                    if source[idx] == "\\" and idx + 1 < n:
                        esc = source[idx + 1]
                        escape_map = {"n": "\n", "t": "\t", "r": "\r", "\\": "\\", "'": "'", '"': '"'}
                        if esc == "\n":
                            line += 1
                        parts.append(escape_map.get(esc, "\\" + esc))
                        idx += 2
                        continue
                    if source[idx] == "\n":
                        line += 1
                    parts.append(source[idx])
                    idx += 1
                if idx < n:
                    idx += 1
                continue
            if ch == '"':
                quoted = True
                idx += 1
                while idx < n and source[idx] != '"':
                    if source[idx] == "\\" and idx + 1 < n:
                        nxt = source[idx + 1]
                        if nxt == "\n":
                            line += 1
                            idx += 2
                            continue
                        if nxt in ('"', "\\", "$", "`"):
                            parts.append(nxt)
                        else:
                            parts.append("\\" + nxt)
                        idx += 2
                        continue
                    if source[idx : idx + 2] == "$(":
                        sub_line = line
                        sub_end = find_matching_cmdsub_end(source, idx + 2)
                        inner = source[idx + 2 : sub_end - 1 if sub_end > idx + 2 and source[sub_end - 1] == ")" else sub_end]
                        nested_snippets.append((inner, sub_line))
                        line += source[idx:sub_end].count("\n")
                        parts.append(source[idx:sub_end])
                        has_shell_var = True
                        idx = sub_end
                        continue
                    if source[idx] == "$":
                        has_shell_var = True
                    if source[idx] == "\n":
                        line += 1
                    parts.append(source[idx])
                    idx += 1
                if idx < n:
                    idx += 1
                continue
            if ch == "\\" and idx + 1 < n:
                if source[idx + 1] == "\n":
                    line += 1
                    idx += 2
                    continue
                parts.append(source[idx + 1])
                idx += 2
                continue
            if ch == "$":
                has_shell_var = True
            parts.append(ch)
            idx += 1

        raw = source[word_start:idx]
        tokens.append(
            Token("WORD", "".join(parts), raw, word_line, quoted=quoted, has_shell_var=has_shell_var)
        )

    return tokens, nested_snippets


def unwrap_command_prefix(cmd: list[Token]) -> list[Token]:
    idx = 0
    while idx < len(cmd):
        head = cmd[idx]
        if head.quoted:
            break
        if head.value == "nohup":
            idx += 1
            continue
        if head.value == "exec":
            idx += 1
            while idx < len(cmd) and not cmd[idx].quoted and cmd[idx].value.startswith("-"):
                flag = cmd[idx].value
                idx += 1
                if flag == "--":
                    break
                if flag == "-a" and idx < len(cmd):
                    idx += 1
            continue
        if head.value == "command":
            idx += 1
            while idx < len(cmd) and not cmd[idx].quoted and cmd[idx].value.startswith("-"):
                flag = cmd[idx].value
                if "v" in flag[1:] or "V" in flag[1:]:
                    return []
                idx += 1
                if flag == "--":
                    break
            continue
        if head.value == "env":
            idx += 1
            while idx < len(cmd):
                tok = cmd[idx]
                if not tok.quoted and tok.value == "--":
                    idx += 1
                    break
                if not tok.quoted and tok.value.startswith("-"):
                    flag = tok.value
                    idx += 1
                    if flag in ("-u", "-C", "--unset", "--chdir") and idx < len(cmd):
                        idx += 1
                    continue
                if not tok.quoted and ENV_ASSIGN_RE.match(tok.raw):
                    idx += 1
                    continue
                break
            continue
        break
    return cmd[idx:]


def is_file_like_token(tok: Token) -> bool:
    if tok.quoted:
        return False
    lower = tok.value.lower()
    if lower.endswith(FILE_LIKE_SUFFIXES):
        return True
    return "/" in tok.value and not any(ch in tok.value for ch in (" ", "|", "(", ")"))


def extract_yq_invocation(cmd: list[Token]) -> YqInvocation | None:
    cmd = unwrap_command_prefix(cmd)
    if not cmd:
        return None
    prog = cmd[0].value
    if prog != "yq" and not prog.endswith("/yq"):
        return None

    args = cmd[1:]
    idx = 0
    saw_subcommand = False
    end_of_flags = False
    positionals: list[Token] = []

    while idx < len(args):
        tok = args[idx]
        val = tok.value

        if not end_of_flags and not tok.quoted and val == "--":
            end_of_flags = True
            idx += 1
            continue

        if not end_of_flags and not tok.quoted and val.startswith("-") and val != "-":
            if val in ("-h", "--help", "-V", "--version"):
                return None
            if val == "--from-file" or val.startswith("--from-file="):
                return None
            if val.startswith("--expression="):
                expr_val = val.split("=", 1)[1]
                if expr_val and not SHELL_VAR_ONLY_RE.match(expr_val):
                    return YqInvocation(expr_val, tok.line, tok.quoted)
                return None
            if val == "--expression":
                if idx + 1 < len(args):
                    expr_tok = args[idx + 1]
                    if expr_tok.value and not (
                        expr_tok.has_shell_var and SHELL_VAR_ONLY_RE.match(expr_tok.value)
                    ):
                        return YqInvocation(expr_tok.value, expr_tok.line, expr_tok.quoted)
                return None
            if val.startswith("--"):
                if "=" not in val and val in YQ_LONG_VALUE_FLAGS:
                    idx += 2
                else:
                    idx += 1
                continue
            chars = val[1:]
            consumes_next = False
            for pos, flag_ch in enumerate(chars):
                if flag_ch in ("h", "V"):
                    return None
                if flag_ch in YQ_SHORT_VALUE_FLAGS:
                    if pos == len(chars) - 1:
                        consumes_next = True
                    break
            idx += 2 if consumes_next else 1
            continue

        if not saw_subcommand and not positionals and not tok.quoted:
            if val in YQ_IGNORED_SUBCOMMANDS:
                return None
            if val in YQ_SUBCOMMANDS:
                saw_subcommand = True
                idx += 1
                continue

        positionals.append(tok)
        idx += 1

    if not positionals:
        return None

    expr_tok = positionals[0]
    if not expr_tok.value.strip():
        return None
    if expr_tok.has_shell_var and SHELL_VAR_ONLY_RE.match(expr_tok.value):
        return None
    if len(positionals) == 1 and is_file_like_token(expr_tok):
        return None
    return YqInvocation(expr_tok.value, expr_tok.line, expr_tok.quoted)


def extract_yq_invocations(source: str, base_line: int = 1) -> list[YqInvocation]:
    tokens, nested_snippets = tokenize_shell(source, base_line=base_line)
    invocations: list[YqInvocation] = []
    in_cmd_pos = True
    current_cmd: list[Token] | None = None
    skip_next_word = False

    def flush() -> None:
        nonlocal current_cmd
        if current_cmd:
            inv = extract_yq_invocation(current_cmd)
            if inv is not None:
                invocations.append(inv)
            current_cmd = None

    for tok in tokens:
        if tok.kind in ("OP", "NEWLINE"):
            flush()
            in_cmd_pos = True
            skip_next_word = False
            continue
        if tok.kind == "REDIR":
            skip_next_word = True
            continue
        if skip_next_word:
            skip_next_word = False
            continue
        if in_cmd_pos:
            if not tok.quoted and tok.value in COMMAND_PREFIX_KEYWORDS:
                continue
            if not tok.quoted and ENV_ASSIGN_RE.match(tok.raw):
                continue
            current_cmd = [tok]
            in_cmd_pos = False
        else:
            assert current_cmd is not None
            current_cmd.append(tok)

    flush()

    for snippet, snippet_line in nested_snippets:
        invocations.extend(extract_yq_invocations(snippet, base_line=snippet_line))

    return invocations


def strip_yq_string_literals(expr: str) -> str:
    out: list[str] = []
    idx = 0
    n = len(expr)
    while idx < n:
        ch = expr[idx]
        if ch in ('"', "'"):
            quote = ch
            out.append(" ")
            idx += 1
            while idx < n and expr[idx] != quote:
                if expr[idx] == "\\" and idx + 1 < n:
                    out.append("\n" if expr[idx + 1] == "\n" else " ")
                    idx += 2
                    continue
                out.append("\n" if expr[idx] == "\n" else " ")
                idx += 1
            if idx < n:
                out.append(" ")
                idx += 1
            continue
        if ch == "#":
            while idx < n and expr[idx] != "\n":
                out.append(" ")
                idx += 1
            continue
        out.append(ch)
        idx += 1
    return "".join(out)


def find_type_tag_comparisons(expr: str) -> list[tuple[int, str, str]]:
    matches: list[tuple[int, str, str]] = []
    n = len(expr)
    idx = 0
    while idx < n:
        ch = expr[idx]
        if ch == "#":
            while idx < n and expr[idx] != "\n":
                idx += 1
            continue
        if ch in ('"', "'"):
            tag_match = YAML_TAG_STR_RE.match(expr[idx:])
            if tag_match:
                yaml_tag = tag_match.group(1) or tag_match.group(2)
                after = idx + tag_match.end()
                rhs = re.match(r"\s*(==|!=)\s*type(?![A-Za-z0-9_$])", expr[after:])
                if rhs:
                    matches.append((idx, rhs.group(1), yaml_tag))
                idx = after
                continue
            quote = ch
            idx += 1
            while idx < n and expr[idx] != quote:
                if expr[idx] == "\\" and idx + 1 < n:
                    idx += 2
                    continue
                idx += 1
            if idx < n:
                idx += 1
            continue
        if expr.startswith("type", idx):
            prev = expr[idx - 1] if idx > 0 else ""
            after = idx + 4
            nxt = expr[after] if after < n else ""
            if prev not in (".", "$", "_") and not prev.isalnum() and nxt != "_" and not nxt.isalnum() and nxt != "$":
                rhs = re.match(r'\s*(==|!=)\s*(?:"(!![A-Za-z0-9_/-]+)"|\'(!![A-Za-z0-9_/-]+)\')', expr[after:])
                if rhs:
                    yaml_tag = rhs.group(2) or rhs.group(3)
                    matches.append((idx, rhs.group(1), yaml_tag))
                    idx = after + rhs.end()
                    continue
        idx += 1
    return matches


def extract_yq_error_line(stderr: str) -> str:
    for raw_line in stderr.splitlines():
        stripped = raw_line.strip()
        if stripped.startswith("Error:"):
            return stripped.removeprefix("Error:").strip()
    for raw_line in stderr.splitlines():
        stripped = raw_line.strip()
        if stripped:
            return stripped
    return "unknown yq parse error"


def check_expression_with_yq(yq_bin: str, expr: str) -> tuple[bool, str]:
    proc = subprocess.run(
        [yq_bin, "-n", "--security-disable-file-ops", "--expression", expr],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode == 0:
        return True, ""

    err = extract_yq_error_line(proc.stderr)
    if PARSE_ERROR_RE.search(err):
        return False, err

    verbose = subprocess.run(
        [yq_bin, "-n", "-v", "--security-disable-file-ops", "--expression", expr],
        capture_output=True,
        text=True,
        check=False,
    )
    combined = f"{verbose.stdout}\n{verbose.stderr}"
    if "Parsing expression:" in combined and "Processing Op:" not in combined:
        return False, err
    return True, ""


def validate_invocation(
    relpath: str,
    inv: YqInvocation,
    yq_bin: str | None,
) -> list[str]:
    errors: list[str] = []

    if yq_bin is not None:
        ok, err = check_expression_with_yq(yq_bin, inv.expression)
        if not ok:
            line_match = YQ_LINE_COL_RE.match(err)
            err_line = inv.line + int(line_match.group(1)) - 1 if line_match else inv.line
            errors.append(
                f'{relpath}:{err_line}: yq expression does not parse with yq-go: {err}. '
                f'yq-go has no if/then/else; branch with select(tag == ...), '
                f'e.g. ((select(tag == "!!str") | ...), (select(tag == "!!map") | ...))'
            )
    else:
        stripped = strip_yq_string_literals(inv.expression)
        if_match = FALLBACK_IF_THEN_RE.search(stripped)
        if if_match:
            err_line = inv.line + stripped[: if_match.start()].count("\n")
            errors.append(
                f'{relpath}:{err_line}: yq expression does not parse with yq-go: '
                f'textual fallback found jq-style "if ... then" conditional. '
                f'yq-go has no if/then/else; branch with select(tag == ...), '
                f'e.g. ((select(tag == "!!str") | ...), (select(tag == "!!map") | ...))'
            )

    for offset, op, yaml_tag in find_type_tag_comparisons(inv.expression):
        err_line = inv.line + inv.expression[:offset].count("\n")
        errors.append(
            f'{relpath}:{err_line}: yq expression compares "type" against YAML tag "{yaml_tag}"; '
            f'yq-go uses "tag", replace with tag {op} "{yaml_tag}" (e.g. tag == "!!map")'
        )

    return errors


def find_tracked_shell_scripts(repo_root: pathlib.Path) -> list[tuple[str, str]]:
    raw = subprocess.check_output(
        ["git", "-C", str(repo_root), "ls-files", "-z"],
        env=clean_git_env(),
    )
    results: list[tuple[str, str]] = []
    for entry in raw.split(b"\0"):
        if not entry:
            continue
        rel = entry.decode("utf-8", errors="surrogateescape")
        path = repo_root / rel
        if not path.is_file():
            continue
        try:
            content = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        first_line = content.splitlines()[0] if content else ""
        if rel.endswith(".sh") or SHELL_SHEBANG_RE.match(first_line):
            results.append((rel, content))
    results.sort(key=lambda item: item[0])
    return results


def check_repo(
    repo_root: pathlib.Path,
    *,
    yq_bin: str | None,
    warn_fallback: bool = True,
) -> list[str]:
    if yq_bin is None and warn_fallback:
        print(
            "WARNING: yq-go not found on PATH; falling back to textual yq expression check",
            file=sys.stderr,
        )
    errors: list[str] = []
    for rel, content in find_tracked_shell_scripts(repo_root):
        for inv in extract_yq_invocations(content):
            errors.extend(validate_invocation(rel, inv, yq_bin))
    return errors


def resolve_default_root() -> pathlib.Path:
    proc = subprocess.run(
        ["git", "rev-parse", "--show-toplevel"],
        capture_output=True,
        text=True,
        check=False,
        env=clean_git_env(),
    )
    if proc.returncode == 0 and proc.stdout.strip():
        return pathlib.Path(proc.stdout.strip()).resolve()
    return pathlib.Path.cwd().resolve()


def run_self_tests(yq_bin: str | None) -> list[str]:
    failures: list[str] = []
    git_env = clean_git_env()

    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        subprocess.run(
            ["git", "init", "-q", str(root)],
            check=True,
            env=git_env,
        )

        scripts = {
            "bad-traefik.sh": (
                "#!/usr/bin/env bash\n"
                "mapfile -t label_lines < <(\n"
                "  yq -r '\n"
                "    explode(.) | .services[strenv(TRAEFIK_SERVICE)].labels // []\n"
                '    | (if type == "!!map" then to_entries | map(.key + "=" + (.value | to_string)) else . end)\n'
                "    | .[]?\n"
                '  \' "${compose_file}"\n'
                ")\n"
            ),
            "bad-docker-mounts.sh": (
                "#!/usr/bin/env bash\n"
                'yq -r "explode(.) | .services[strenv(MOUNT_SERVICE)].volumes // [] | .[] | '
                '(if tag == \\"!!str\\" then \\"short\\t\\" + . else \\"long\\t\\" + (.type // \\"\\") end)" "${compose_file}"\n'
            ),
            "bad-type-tag.sh": (
                "#!/usr/bin/env bash\n"
                'yq -r \'select(type == "!!map") | keys | .[]\' "${compose_file}"\n'
            ),
            "bad-shebang-script": (
                "#!/usr/bin/env bash\n"
                "yq -r '(if tag == \"!!str\" then . else \"\" end)' \"${file}\"\n"
            ),
            "good-select.sh": (
                "#!/usr/bin/env bash\n"
                "yq -r '\n"
                "  explode(.) | .services[strenv(TRAEFIK_SERVICE)].labels // []\n"
                '  | ((select(tag == "!!map") | to_entries | .[] | .key + "=" + (.value | to_string)), (select(tag == "!!seq") | .[]))\n'
                '\' "${compose_file}"\n'
                "yq -r -0 -N '\n"
                "  explode(.) | .services | to_entries | .[] | .key as $service | .value.volumes[]? |\n"
                '  ((select(tag == "!!str") | [$service, "short", "", ., ""]),\n'
                '   (select(tag == "!!map") | [$service, "long", (.type // ""), (.source // ""), (.bind.propagation // "")])) | .[]\n'
                '\' "${compose_file}"\n'
                'yq -e \'.services.app.volumes // [] | any_c(.type == "bind")\' "${compose_file}"\n'
            ),
            "good-shell-if.sh": (
                "#!/usr/bin/env bash\n"
                "for command in find yq; do\n"
                '  command -v "${command}" >/dev/null 2>&1 || exit 2\n'
                "done\n"
                "if ! yq -e '.providers.docker.exposedByDefault == false' \"${file}\" >/dev/null 2>&1; then\n"
                "  echo bad\n"
                "elif HARDENING_SERVICE=app yq -e '.services[strenv(HARDENING_SERVICE)].cap_drop // [] | any_c(. == \"ALL\")' \"${file}\" >/dev/null 2>&1; then\n"
                "  echo ok\n"
                "fi\n"
                "cat <<'YAML'\n"
                "note: yq -r '(if tag == \"!!str\" then . else . end)'\n"
                "YAML\n"
            ),
        }

        for name, body in scripts.items():
            (root / name).write_text(body, encoding="utf-8")

        subprocess.run(
            ["git", "-C", str(root), "add", *scripts.keys()],
            check=True,
            env=git_env,
        )

        modes: list[tuple[str, str | None]] = [("fallback", None)]
        if yq_bin is not None:
            modes.insert(0, ("yq-go", yq_bin))

        for mode_name, mode_yq in modes:
            errs = check_repo(root, yq_bin=mode_yq, warn_fallback=False)

            def expect_file_error(filename: str, substr: str) -> None:
                if not any(e.startswith(f"{filename}:") and substr in e for e in errs):
                    failures.append(
                        f"self-test [{mode_name}] expected {filename} to fail with {substr!r}, got: {errs}"
                    )

            def expect_file_clean(filename: str) -> None:
                matching = [e for e in errs if e.startswith(f"{filename}:")]
                if matching:
                    failures.append(
                        f"self-test [{mode_name}] expected {filename} to pass, got: {matching}"
                    )

            expect_file_error("bad-traefik.sh", "yq expression does not parse with yq-go")
            expect_file_error("bad-traefik.sh", 'tag == "!!map"')
            expect_file_error("bad-docker-mounts.sh", "yq expression does not parse with yq-go")
            expect_file_error("bad-type-tag.sh", 'tag == "!!map"')
            expect_file_error("bad-shebang-script", "yq expression does not parse with yq-go")
            expect_file_clean("good-select.sh")
            expect_file_clean("good-shell-if.sh")

    return failures


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="scripts/check-yq-expressions.py",
        description="Validate yq-go expressions in tracked shell scripts.",
    )
    parser.add_argument(
        "--root",
        type=pathlib.Path,
        help="Repository root directory to scan (defaults to repo containing cwd).",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run self-tests against a temporary git repository.",
    )
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    yq_bin = detect_yq_go()

    if args.self_test:
        failures = run_self_tests(yq_bin)
        if failures:
            for item in failures:
                print(item, file=sys.stderr)
            return 1
        print("yq-go expression checker self-tests passed.")
        return 0

    repo_root = args.root.resolve() if args.root else resolve_default_root()
    errors = check_repo(repo_root, yq_bin=yq_bin)
    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
