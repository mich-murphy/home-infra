"""Directed lifecycle tests for the disposable Lima guest only."""

import os
import socket
import subprocess
import sys
import tempfile
import unittest
import uuid
from contextlib import contextmanager
from pathlib import Path

import yaml

LAB = Path('/opt/storage-lab')
TARGET = Path('/mnt/lab')
EXPORT = Path('/srv/primary/nextcloud-data')
LOCAL = Path('/under/nextcloud-data')
SOURCE = '127.0.0.1:/srv/primary'


def run(*args, check=True, **kwargs):
    result = subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **kwargs)
    if check and result.returncode:
        raise RuntimeError(f'{args}: {result.returncode}\n{result.stdout}')
    return result


def output(*args):
    return run(*args).stdout.strip()


def play(mode='rw', fault='', tags='storage'):
    options = yaml.safe_load((LAB / 'ansible/roles/docker-host/defaults/main.yaml').read_text())['nfs_mount_opts']
    options = options.replace('rw,', mode + ',').replace('retry=3', 'retry=0').replace('240s', '10s')
    result = run('ansible-playbook', '-i', 'localhost,', 'play.yaml', '--tags', tags,
                 '-e', 'nfs_mount_opts=' + options, env={**os.environ, 'LAB_FAULT': fault}, check=False)
    if fault == 'switch' and result.returncode:
        if 'refusing an unsafe source swap' in result.stdout:
            return
    if result.returncode != (75 if fault == 'interrupt' else 0):
        raise RuntimeError(f'play {mode} {fault}: {result.returncode}\n{result.stdout}')
    if fault != 'interrupt':
        lines = result.stdout.splitlines()
        for index, line in enumerate(lines):
            if line.startswith('TASK [Remount existing NFS shares'):
                print('Remount:', lines[index + 1].strip(), flush=True)
            if line.startswith('localhost '):
                print(line.strip(), flush=True)


@contextmanager
def outage(action):
    rule = ['OUTPUT', '-d', '127.0.0.1', '-p', 'tcp', '--dport', '2049', '-j', action]
    run('iptables', '-I', *rule)
    try:
        yield
    finally:
        run('iptables', '-D', *rule)


class StorageLifecycle(unittest.TestCase):
    def setUp(self):
        play()
        self.addCleanup(self.reset_mount)
        self.assertEqual((TARGET / 'identity').read_text(), 'primary\n')
        self.assertEqual((LOCAL.parent / 'identity').read_text(), 'local\n')
        self.assertIn('vers=4.2', output('findmnt', '-rn', '-o', 'FS-OPTIONS', '-M', TARGET))
        self.check_modes('rw', 'rw')

    def reset_mount(self):
        run('systemctl', 'stop', 'mnt-lab.automount', 'mnt-lab.mount')
        run('systemctl', 'reset-failed', 'mnt-lab.mount', 'mnt-lab.automount')
        self.assertEqual((TARGET / 'identity').read_text(), 'local\n')

    def check_modes(self, live, saved):
        actual = []
        for flags in (['-M', TARGET], ['--fstab', '-T', TARGET]):
            row = output('findmnt', '-rn', '-o', 'TARGET,SOURCE,OPTIONS', *flags)
            path, source, options = row.split()
            self.assertEqual((path, source), (str(TARGET), SOURCE))
            modes = {'ro', 'rw'}.intersection(options.split(','))
            self.assertEqual(len(modes), 1)
            actual.append(modes.pop())
        print(f'{SOURCE} live={actual[0]} fstab={actual[1]}', flush=True)
        self.assertEqual(actual, [live, saved])

    def container(self, name, *command, check=True):
        result = run('docker', 'run', '--pull=never', '-d', '--name', name, '--network=none',
                     '--user=1234:1234', '-v', '/mnt/lab/nextcloud-data:/data:rslave',
                     'lab-consumer', '/bin/busybox', *command, check=check)
        self.addCleanup(run, 'docker', 'rm', '-f', name)
        return result

    def startup(self, automount):
        play(tags='startup')
        self.container('warm', 'sh', '-c', 'echo warm > /data/warm')
        self.assertEqual(output('docker', 'wait', 'warm'), '0')
        self.assertEqual((EXPORT / 'warm').read_text(), 'warm\n')
        run('systemctl', 'stop', 'docker.socket', 'docker.service')
        run('systemctl', 'stop', 'mnt-lab.mount')
        if automount:
            run('systemctl', 'start', 'mnt-lab.automount')
        with outage('REJECT'):
            run('systemctl', 'start', 'docker')
            self.assertEqual(output('systemctl', 'show', '-p', 'ActiveState', '--value', 'mnt-lab.mount'), 'failed')
            output('docker', 'version')
            stack = [line.split(' - ')[1].split()[0] for line in Path('/proc/self/mountinfo').read_text().splitlines()
                     if line.split()[4] == str(TARGET)]
            self.assertEqual(stack, ['autofs'] if automount else [])
            marker = uuid.uuid4().hex
            trial = self.container('cold', 'sh', '-c', f'echo cold > /data/{marker}', check=False)
            written = trial.returncode == 0 and output('docker', 'wait', 'cold') == '0'
            print(f'mounts={stack} create={trial.returncode} written={written} local={(LOCAL / marker).exists()}', flush=True)
            self.assertFalse((LOCAL / marker).exists(), 'write reached the hidden local filesystem')
            if written:
                self.assertEqual((EXPORT / marker).read_text(), 'cold\n')
            elif trial.returncode:
                self.assertIn('/mnt/lab/nextcloud-data', trial.stdout)
                self.assertIn('no such device', trial.stdout)

    def test_export_only_writes(self):
        self.startup(automount=True)

    def test_export_only_writes_without_automount(self):
        self.startup(automount=False)

    def test_shared_export_recovery(self):
        ids = [self.container(name, 'tail', '-f', '/dev/null').stdout.strip() for name in ('writer', 'reader')]
        write = ['docker', 'exec', ids[0], '/bin/busybox', 'sh', '-c']
        read = ['docker', 'exec', ids[1], '/bin/busybox', 'cat']
        run(*write, 'echo baseline > /data/before')
        self.assertEqual(run(*read, '/data/before').stdout, 'baseline\n')
        marker = uuid.uuid4().hex
        with outage('DROP'):
            writer = subprocess.Popen([*write, f'echo writing; echo {marker} > /data/{marker}'], stdout=subprocess.PIPE)
            self.assertEqual(writer.stdout.readline(), b'writing\n')
            with self.assertRaises(subprocess.TimeoutExpired):
                writer.wait(timeout=3)
            (Path('/srv/other') / marker).write_text(marker)
            self.assertEqual((Path('/mnt/control') / marker).read_text(), marker)
            counters = output('iptables', '-nvxL', 'OUTPUT').splitlines()[2].split()
            self.assertEqual(counters[2], 'DROP')
            self.assertGreater(int(counters[0]), 0)
        writer.communicate(timeout=120)
        self.assertEqual(writer.returncode, 0)
        self.assertEqual(run(*read, f'/data/{marker}').stdout, marker + '\n')
        self.assertEqual((EXPORT / marker).read_text(), marker + '\n')
        self.assertFalse((LOCAL / marker).exists())
        print(f'blocked_packets={counters[0]} control=ok reader=ok export=ok local=False', flush=True)

    def test_replay_effective_state(self):
        play('ro')
        self.check_modes('ro', 'ro')
        play('rw')
        self.check_modes('rw', 'rw')
        play('ro', fault='interrupt')
        self.check_modes('rw', 'ro')
        play('ro')
        self.check_modes('ro', 'ro')

    def test_source_switch_after_pin(self):
        helper = LAB / 'ansible/roles/docker-host/files/reconcile-nfs.py'
        with tempfile.TemporaryDirectory() as directory:
            wrapper = Path(directory) / 'mount'
            wrapper.write_text("""#!/bin/sh
set -eu
/usr/bin/mount --bind /mnt/control /mnt/lab
findmnt --uniq -rn -o ID,SOURCE,VFS-OPTIONS -M /mnt/lab > /run/overmount
exec /usr/bin/mount "$@"
""")
            wrapper.chmod(0o755)
            witness = Path('/run/overmount')
            witness.unlink(missing_ok=True)
            result = run(sys.executable, helper, TARGET, SOURCE, 'ro,vers=4.2,proto=tcp,hard', 'unchanged',
                         env={**os.environ, 'PATH': directory + ':' + os.environ['PATH']}, check=False)
        before = witness.read_text().strip()
        after = output('findmnt', '--uniq', '-rn', '-o', 'ID,SOURCE,VFS-OPTIONS', '-M', TARGET)
        print(f'overmount={before} after={after}', flush=True)
        self.assertIn(':/srv/other rw', before)
        self.assertEqual(after, before)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('refusing an unsafe source swap', result.stdout)
        run('umount', TARGET)
        self.check_modes('ro', 'rw')

    def test_source_switch(self):
        witness = Path('/run/switched')
        witness.unlink(missing_ok=True)
        play('ro', fault='switch')
        before = witness.read_text().strip()
        after = output('findmnt', '-rn', '-o', 'ID,SOURCE,VFS-OPTIONS', '-M', TARGET)
        print(f'switched={before} after={after}', flush=True)
        self.assertIn(':/srv/other rw', before)
        self.assertEqual((TARGET / 'identity').read_text(), 'other\n')
        self.assertEqual(after, before)


if __name__ == '__main__':
    if socket.gethostname().split('.')[0] != 'lima-storage' or os.getuid() != 0:
        raise SystemExit('Run tests/storage/run.sh from the host')
    os.chdir(LAB / 'tests/storage')
    os.environ['PATH'] = str(LAB / 'venv/bin') + ':' + os.environ['PATH']
    unittest.main(verbosity=2)
