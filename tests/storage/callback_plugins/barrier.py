"""Inject deterministic faults between unmodified storage tasks in the guest."""

import os
import subprocess
from pathlib import Path

from ansible.plugins.callback import CallbackBase


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = "notification"
    CALLBACK_NAME = "barrier"

    def v2_playbook_on_task_start(self, task, is_conditional):
        fault = os.environ.get("LAB_FAULT")
        if fault == "interrupt" and task.name == "Reload systemd after NFS fstab changes":
            os._exit(75)
        if fault == "switch" and task.name == "Persist active NFS fstab entries":
            subprocess.run(["umount", "/mnt/lab"], check=True)
            subprocess.run(["mount", "--bind", "/mnt/control", "/mnt/lab"], check=True)
            state = subprocess.check_output([
                "findmnt", "-rn", "-o", "ID,SOURCE,VFS-OPTIONS", "-M", "/mnt/lab"
            ])
            Path("/run/switched").write_bytes(state)
