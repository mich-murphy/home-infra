"""Run the repository's Python checks and Ansible templates, not playbooks."""

import json
import runpy
import sys
from pathlib import Path

import yaml
from ansible.parsing.dataloader import DataLoader
from ansible.template import Templar

ROOT = Path(__file__).resolve().parents[2]
comments = runpy.run_path(str(ROOT / "scripts/check-comments.py"))
conditions = runpy.run_path(str(ROOT / "ansible/tests/check-assert-expressions.py"))
loader = DataLoader()


def load(path):
    return loader.load_from_file(str(ROOT / "ansible" / path), trusted_as_template=True)


router = load("group_vars/routeros.yaml")


def observe(operation, data):
    match operation:
        case "comments":
            return comments["check_non_ast_file"](**data)
        case "policy":
            return comments["check_todo_and_suppressions"](**data)
        case "conditions":
            source = data if isinstance(data, str) else json.dumps(data)
            return conditions["check_yaml_doc"](yaml.safe_load(source), "fixture.yaml")
        case "version":
            template = Templar(loader=loader, variables={**router, "routeros_version": data})
            return {key: template.template(router["routeros_" + key])
                    for key in ("version_number", "version_is_patched", "ip_service_source_key")}
        case _:
            raise ValueError(operation)


for line in sys.stdin:
    print(json.dumps(observe(*json.loads(line))), flush=True)
