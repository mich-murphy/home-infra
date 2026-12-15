import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { Database, test as hegel } from '@hegeldev/hegel';
import * as g from '@hegeldev/hegel/generators';

const checker = join(import.meta.dirname, '../../scripts/check-comments.py');

test('comment-cli-agreement', t => {
  const cwd = mkdtempSync(join(tmpdir(), 'comment-check-'));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const options = { cwd, encoding: 'utf8', env: { PATH: process.env.PATH } };
  execFileSync('git', ['init', '-q'], options);
  const files = ['main.tf', 'init.tftpl', 'hosts.ini', 'a.cfg', 'a.toml', '.gitignore'];
  for (const file of files) writeFileSync(join(cwd, file), '');
  execFileSync('git', ['add', '-f', ...files], options);

  hegel(tc => {
    const file = tc.draw(g.sampledFrom(files));
    const lines = tc.draw(g.arrays(g.sampledFrom(['# note', '# https://example.org/', ''])));
    for (const path of files) writeFileSync(join(cwd, path), path === file ? lines.join('\n') : '');
    const expected = lines.flatMap((line, i) => line === '# note' ? [`${file}:${i + 1}`] : []);
    for (const mode of [file, '--all']) {
      const result = spawnSync(checker, [mode], options);
      if (result.error) throw result.error;
      assert.equal(result.status, expected.length ? 1 : 0, result.stderr);
      const diagnostics = result.stderr.trim().split('\n').filter(Boolean);
      assert.deepEqual(diagnostics.map(s => s.split(': comment rejected')[0]), expected);
    }
  }, { testCases: 100, database: Database.disabled });
});
