#!/usr/bin/env python3
"""Catch unquoted YAML-mapping bugs in Ansible assert.that and when expressions.

In YAML, an unquoted scalar containing ': ' (for example a string literal like
'INPUT DROP (managed: routeros role)' inside a Jinja condition) is silently
parsed as a mapping instead of a string. Neither check-yaml, ansible-lint, nor
ansible-playbook --syntax-check rejects it; it only fails at runtime.
"""

from __future__ import annotations

import pathlib
import sys
import yaml


def iter_tasks(node: object):
    if isinstance(node, list):
        for item in node:
            yield from iter_tasks(item)
    elif isinstance(node, dict):
        # Play-level or block-level task lists.
        for key in ("tasks", "pre_tasks", "post_tasks", "handlers", "block", "rescue", "always"):
            if key in node:
                yield from iter_tasks(node[key])
        # Actual task dictionary (not a play).
        if not any(k in node for k in ("hosts", "import_playbook")):
            yield node


def check_conditions(
    errors: list[str],
    relpath: str,
    task_name: str,
    field: str,
    value: object,
) -> None:
    items = value if isinstance(value, list) else [value]
    for idx, item in enumerate(items):
        if isinstance(item, dict):
            errors.append(
                f"{relpath}: task '{task_name}' {field}[{idx}] parsed as a YAML mapping "
                f"({item!r}); quote the expression so ': ' is not treated as a key/value separator"
            )
        elif not isinstance(item, (str, bool)):
            errors.append(
                f"{relpath}: task '{task_name}' {field}[{idx}] must be a string or boolean, "
                f"got {type(item).__name__}"
            )


def check_yaml_doc(doc: object, relpath: str) -> list[str]:
    errors: list[str] = []
    for task in iter_tasks(doc):
        task_name = str(task.get("name", "<unnamed>"))
        for key in ("ansible.builtin.assert", "assert"):
            if key in task and isinstance(task[key], dict) and "that" in task[key]:
                check_conditions(errors, relpath, task_name, f"{key}.that", task[key]["that"])
        if "when" in task:
            check_conditions(errors, relpath, task_name, "when", task["when"])
    return errors


def check_ansible_dir(ansible_dir: pathlib.Path) -> list[str]:
    errors: list[str] = []
    patterns = (
        "roles/*/tasks/*.yaml",
        "roles/*/tasks/*.yml",
        "roles/*/handlers/*.yaml",
        "roles/*/handlers/*.yml",
        "tests/*.yaml",
        "tests/*.yml",
        "run.yaml",
    )
    files: list[pathlib.Path] = []
    for pattern in patterns:
        files.extend(ansible_dir.glob(pattern))

    for path in sorted(set(files)):
        relpath = path.relative_to(ansible_dir).as_posix()
        with path.open("r", encoding="utf-8") as fh:
            doc = yaml.safe_load(fh)
        errors.extend(check_yaml_doc(doc, relpath))
    return errors


def run_negative_fixtures() -> list[str]:
    failures: list[str] = []

    unquoted_assert = yaml.safe_load(
        """
- name: Assert router input ends in the managed drop
  ansible.builtin.assert:
    that:
      - (_input_rules | last).comment | default('') == 'INPUT DROP (managed: routeros role)'
"""
    )
    errs = check_yaml_doc(unquoted_assert, "fixture/assert.yaml")
    if not any("parsed as a YAML mapping" in e for e in errs):
        failures.append("expected unquoted assert.that fixture to fail")

    unquoted_when = yaml.safe_load(
        """
- name: Skip managed rule
  ansible.builtin.debug:
    msg: ok
  when:
    - item.comment == 'rule (managed: routeros role)'
"""
    )
    errs = check_yaml_doc(unquoted_when, "fixture/when.yaml")
    if not any("parsed as a YAML mapping" in e for e in errs):
        failures.append("expected unquoted when fixture to fail")

    return failures


def main(argv: list[str]) -> int:
    run_fixtures = True
    if len(argv) == 3 and argv[1] == "--root":
        ansible_dir = pathlib.Path(argv[2]) / "ansible"
        run_fixtures = False
    elif len(argv) == 1:
        ansible_dir = pathlib.Path(__file__).resolve().parent.parent
    else:
        print("Usage: ansible/tests/check-assert-expressions.py [--root DIR]", file=sys.stderr)
        return 2

    errors = check_ansible_dir(ansible_dir)
    if run_fixtures:
        errors.extend(run_negative_fixtures())

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1

    print("Ansible assert.that and when YAML-expression checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
