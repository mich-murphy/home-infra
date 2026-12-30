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


storage = load("roles/docker-host/tasks/storage-state.yaml")
guard, = (task for task in storage if "ansible.builtin.assert" in task)
startup = load("roles/docker-host/tasks/startup.yaml")
dropin, = (task for task in startup if "ansible.builtin.copy" in task)
router = load("group_vars/routeros.yaml")
mounts = load("roles/docker-host/defaults/main.yaml")["nfs_mounts"]
pv, _ = yaml.safe_load_all((ROOT / "kubernetes/apps/nextcloud/storage.yaml").read_text())


def observe(operation, data):
    match operation:
        case "comments":
            return comments["check_non_ast_file"](**data)
        case "policy":
            return comments["check_todo_and_suppressions"](**data)
        case "conditions":
            source = data if isinstance(data, str) else json.dumps(data)
            return conditions["check_yaml_doc"](yaml.safe_load(source), "fixture.yaml")
        case "probe":
            return {
                task["register"]: Templar(loader=loader, variables={
                    task["register"]: {"rc": data}
                }).evaluate_conditional(task["failed_when"])
                for task in storage if "ansible.builtin.command" in task
            }
        case "guard":
            index = data["index"]
            template = Templar(loader=loader, variables={
                **guard["vars"],
                "item": data["mounts"][index],
                "ansible_loop": {"index0": index},
                "active_nfs_mount_state": {"results": data["active"]},
                "configured_nfs_mount_state": {"results": data["configured"]},
            })
            return all(template.evaluate_conditional(expr)
                       for expr in guard["ansible.builtin.assert"]["that"])
        case "dropin":
            template = Templar(loader=loader, variables={
                **dropin["vars"],
                "nfs_mounts": data,
                "docker_nfs_mount_units": {"results": [{"stdout": unit} for unit in data]},
            })
            return {
                "content": template.template(dropin["ansible.builtin.copy"]["content"]),
                "order": [next(key for key in task if key.startswith("ansible.builtin."))
                          for task in startup if task.get("ansible.builtin.meta") == "flush_handlers"
                          or task is dropin or task.get("ansible.builtin.systemd_service", {}).get("name") == "docker"],
            }
        case "nextcloud":
            template = Templar(loader=loader, variables={
                "network": {"infrastructure": {"truenas": data}}
            })
            return {
                "mounts": template.template(mounts),
                "nfs": pv["spec"]["nfs"],
                "truenas": yaml.safe_load((ROOT / "network/inventory.yaml").read_text())["network"]["infrastructure"]["truenas"],
            }
        case "version":
            template = Templar(loader=loader, variables={**router, "routeros_version": data})
            return {key: template.template(router["routeros_" + key])
                    for key in ("version_number", "version_is_patched", "ip_service_source_key")}
        case _:
            raise ValueError(operation)


for line in sys.stdin:
    print(json.dumps(observe(*json.loads(line))), flush=True)
