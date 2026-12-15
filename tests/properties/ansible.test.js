import assert from 'node:assert/strict';
import * as g from '@hegeldev/hegel/generators';
import { observe, property } from './property.js';

const id = g.integers({ minValue: 0 });
const filesystem = g.sampledFrom(['nfs', 'nfs4', 'ext4', 'nfs42']);

for (const idle of [false, true]) {
  property(idle ? 'idle-backing-identity' : 'mount-source-identity', async tc => {
    const mounts = tc.draw(g.arrays(id, { minSize: 1, unique: true })).map(n => ({
      local_path: `/mnt/data${n}`, nfs_share: `nas:/data${n}`,
    }));
    const index = tc.draw(g.integers({ minValue: 0, maxValue: mounts.length - 1 }));
    const { local_path: path, nfs_share: share } = mounts[index];
    const active = mounts.map(m => ({ rc: 0, stdout: `${m.local_path} ${m.nfs_share} nfs4` }));
    const configured = mounts.map(m => ({ rc: 0, stdout: `${m.nfs_share} nfs` }));
    const source = tc.draw(g.sampledFrom([share, `${share}0`, `other:/${path}`, mounts[0].nfs_share]));
    const fs = tc.draw(filesystem);
    const matches = source === share && ['nfs', 'nfs4'].includes(fs);
    const absent = tc.draw(g.booleans());
    let expected;
    if (idle) {
      const owner = tc.draw(g.sampledFrom(['systemd-1', 'systemd-10', 'other']));
      active[index] = { rc: 0, stdout: `${path} ${owner} autofs` };
      configured[index] = absent ? { rc: 1, stdout: '' } : { rc: 0, stdout: `${source} ${fs}` };
      expected = owner === 'systemd-1' && !absent && matches;
    } else {
      const target = tc.draw(g.sampledFrom([path, `${path}0`, mounts[0].local_path]));
      active[index] = absent ? { rc: 1, stdout: '' } : { rc: 0, stdout: `${target} ${source} ${fs}` };
      configured[index] = { rc: 0, stdout: `${tc.draw(g.booleans()) ? share : 'nas:/old'} nfs4` };
      expected = absent || (target === path && matches);
    }
    assert.equal(await observe('guard', { mounts, active, configured, index }), expected);
  });
}

property('mount-probe-status', async tc => {
  const rc = tc.draw(g.oneOf(g.integers({ minValue: 0, maxValue: 255 }), g.sampledFrom([0, 1, 2])));
  assert.deepEqual(await observe('probe', rc), {
    active_nfs_mount_state: rc > 1,
    configured_nfs_mount_state: rc > 1,
  });
});

property('boot-unit-dependencies', async tc => {
  const names = tc.draw(g.arrays(g.text({ alphabet: 'abc012_-', minSize: 1 }), { unique: true }));
  const units = names.map(name => `mnt-${name.replaceAll('-', '\\x2d')}.mount`);
  const { content: rendered, order } = await observe('dropin', units);
  assert.deepEqual(order, ['ansible.builtin.copy', 'ansible.builtin.meta', 'ansible.builtin.systemd_service']);
  const lines = rendered.trim().split('\n').map(line => line.trim());
  assert.equal(lines[0], '[Unit]');
  assert.doesNotMatch(rendered, /^\s*(Requires|RequiresMountsFor|BindsTo|PartOf)\s*=/m);
  for (const key of ['Wants', 'After']) {
    const actual = lines.filter(line => line.startsWith(`${key}=`))
      .flatMap(line => line.slice(key.length + 1).split(/\s+/));
    const required = ['network-online.target', ...units];
    if (key === 'After') required.push('remote-fs.target');
    assert.deepEqual(actual.sort(), required.sort());
  }
});

property('nextcloud-storage-join', async tc => {
  const octet = g.integers({ minValue: 0, maxValue: 255 });
  const nas = tc.draw(g.tuples(octet, octet, octet, octet)).join('.');
  const relative = tc.draw(g.arrays(g.text({ alphabet: 'abc012_-', minSize: 1 }))).join('/');
  const { mounts, volumes } = await observe('nextcloud', nas);
  for (const service of volumes) {
    const binds = service.filter(v => v.target === '/var/www/html/data');
    assert.equal(binds.length, 1);
    const [bind] = binds;
    assert.equal(bind.type, 'bind');
    const hostPath = `${bind.source}/${relative}`;
    const [root] = mounts.filter(m => hostPath.startsWith(m.local_path + '/'))
      .sort((a, b) => b.local_path.length - a.local_path.length);
    assert.ok(root, hostPath);
    assert.equal(root.nfs_share + hostPath.slice(root.local_path.length),
      `${nas}:/mnt/slow/owncloud/nextcloud-data/${relative}`);
  }
});

const component = g.oneOf(id, g.sampledFrom([0, 1, 2, 3, 7, 8, 9, 23, 24, 25, 26]));
function release(tc) {
  const major = tc.draw(g.oneOf(g.sampledFrom([6, 7, 8]), g.sampledFrom([7]), id));
  const minor = tc.draw(component);
  const patch = tc.draw(g.booleans()) ? tc.draw(component) : null;
  const suffix = tc.draw(g.sampledFrom(['', ' (stable)', ' (long-term)', 'rc2 (testing)']));
  const number = [major, minor, patch].filter(n => n !== null).join('.');
  return { major, minor, patch: patch ?? 0, number, version: number + suffix };
}

property('release-floor-selection', async tc => {
  const { major, minor, patch, number, version } = release(tc);
  const expected = major > 7 || (major === 7 && (
    minor > 25 || (minor === 25 && patch >= 3) || (minor === 24 && patch >= 8)
  ));
  const result = await observe('version', version);
  assert.equal(result.version_number, number);
  assert.equal(result.version_is_patched, expected);
});

property('service-field-selection', async tc => {
  const { major, minor, version } = release(tc);
  const newer = major > 7 || (major === 7 && minor >= 24);
  const result = await observe('version', version);
  assert.equal(result.ip_service_source_key, newer ? 'available-from' : 'address');
});

const condition = g.oneOf(g.text(), g.booleans(), id, g.sampledFrom([null, { managed: 'role' }, []]));
property('condition-diagnostics', async tc => {
  const section = tc.draw(g.sampledFrom(['tasks', 'pre_tasks', 'post_tasks', 'handlers']));
  const layers = tc.draw(g.arrays(g.sampledFrom(['block', 'rescue', 'always'])));
  const expected = [];
  const tasks = tc.draw(g.arrays(id, { unique: true, minSize: 1 })).map(n => {
    const name = `check-${n}`;
    const key = tc.draw(g.sampledFrom(['assert', 'ansible.builtin.assert']));
    function field(label) {
      const value = tc.draw(g.oneOf(g.arrays(condition), condition));
      const items = Array.isArray(value) ? value : [value];
      items.forEach((value, i) => {
        if (typeof value === 'string' || typeof value === 'boolean') return;
        const kind = value === null ? 'NoneType' : Array.isArray(value) ? 'list'
          : typeof value === 'number' ? 'int' : 'mapping';
        expected.push(`${name} ${label}[${i}] ${kind}`);
      });
      return value;
    }
    return { name, [key]: { that: field(`${key}.that`) }, when: field('when'), vars: { unrelated: { a: 1 } } };
  });
  const body = layers.reduce((inner, key) => [{ [key]: inner }], tasks);
  const errors = await observe('conditions', [{ hosts: 'localhost', [section]: body }]);
  const actual = errors.map(error => {
    const [, name, field, kind] = error.match(/^fixture.yaml: task '([^']+)' (\S+) (?:parsed as a YAML (mapping)|must be a string or boolean, got \w+)/);
    return `${name} ${field} ${kind ?? error.split(' ').at(-1)}`;
  });
  assert.deepEqual(actual.sort(), expected.sort());
});

property('condition-diagnostics: quote the whole colon-space scalar', async tc => {
  const label = tc.draw(g.text({ alphabet: 'abcdefghijklmnopqrstuvwxyz', minSize: 1 }));
  const expr = `result == 'managed: ${label}'`;
  const key = tc.draw(g.sampledFrom(['when', 'assert', 'ansible.builtin.assert']));
  const prefix = key === 'when' ? 'when:\n    ' : `${key}:\n    that:\n      `;
  const task = value => `- name: sample\n  ${prefix}- ${value}\n`;
  const errors = await observe('conditions', task(expr));
  assert.equal(errors.length, 1);
  assert.match(errors[0], /parsed as a YAML mapping/);
  assert.deepEqual(await observe('conditions', task(JSON.stringify(expr))), []);
});
