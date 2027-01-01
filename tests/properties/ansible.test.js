import assert from 'node:assert/strict';
import * as g from '@hegeldev/hegel/generators';
import { observe, property } from './property.js';

const id = g.integers({ minValue: 0 });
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
