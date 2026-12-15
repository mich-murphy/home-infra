import assert from 'node:assert/strict';
import * as g from '@hegeldev/hegel/generators';
import { observe, property } from './property.js';

const word = g.text({ alphabet: 'abcdefghijklmnopqrstuvwxyz0123456789' });
const blanks = g.arrays(g.sampledFrom(['', ' ', '\t']));
const python = 'ansible/roles/common/files/redact-cloud-init-tailscale-keys';

async function checkLines(path, lines, expected) {
  const content = lines.join('\n') + '\n';
  const errors = await observe('comments', { path, content });
  const locations = errors.map(error => {
    assert.ok(error.startsWith(`${path}:`));
    const [, line, kind] = error.match(/:(\d+): (block comment|comment) rejected/);
    return [Number(line), kind];
  });
  assert.deepEqual(locations, expected, content);
}

const literals = [
  ['HCL quoted', 'main.tf', s => [`locals { value = "${s}" }`]],
  ['HCL interpolation', 'main.tf', s => [`locals { value = "\${upper("${s}")}" }`]],
  ['HCL heredoc', 'main.tf', s => ['locals {', '  value = <<-END', `    ${s}`, '  END', '}']],
  ['JSONC', '.vscode/settings.json', s => [JSON.stringify({ value: s })]],
  ['TOML', 'test.toml', s => [`value = ${JSON.stringify(s)}`]],
  ['TOML multiline', 'test.toml', s => ['value = """', s, '"""']],
  ['TOML closing quotes', 'test.toml', s => [`value = """${s}""""`]],
  ['YAML quoted', 'ansible/.ansible-lint', s => [`value: '${s}'`]],
  ['YAML plain', 'ansible/.ansible-lint', s => [`value: tag${s}`]],
  ['YAML block', 'ansible/.ansible-lint', s => ['value: |', `  ${s}`]],
  ['Python', python, s => ['#!/usr/bin/python3', `value = ${JSON.stringify(s)}`]],
];

for (const [format, path, render] of literals) {
  property(`literal-comment-boundaries: ${format}`, async tc => {
    const slash = path === 'main.tf' || path.endsWith('.json');
    const marker = tc.draw(g.sampledFrom(slash ? ['#', '//', '/*text*/'] : ['#']));
    const literal = marker + tc.draw(word);
    const lines = render(literal);
    lines.push(...tc.draw(blanks));
    const prefix = path.endsWith('.json') ? '//' : slash && tc.draw(g.booleans()) ? '//' : '#';
    lines.push(`${prefix} https://example.org/${tc.draw(word)}`);
    const expected = [];
    if (tc.draw(g.booleans())) {
      lines.push(`${prefix} prose ${tc.draw(word)}`);
      expected.push([lines.length, 'comment']);
    }
    if (slash && tc.draw(g.booleans())) {
      lines.push(`/* ${tc.draw(word)}`, '*/');
      expected.push([lines.length - 1, 'block comment']);
    }
    await checkLines(path, lines, expected);
  });
}

property('literal-comment-boundaries: TOML inline comment after multiline quotes', async tc => {
  const quote = tc.draw(g.sampledFrom(['"', "'"]));
  const extra = tc.draw(g.integers({ minValue: 0, maxValue: 2 }));
  const value = quote.repeat(3) + 'text' + tc.draw(word) + quote.repeat(3 + extra);
  const lines = [...tc.draw(blanks), `value = ${value} # prose`];
  await checkLines('test.toml', lines, [[lines.length, 'comment']]);
});

property('literal-comment-boundaries: escaped JSON strings', async tc => {
  const data = tc.draw(g.text());
  const lines = [JSON.stringify({ data, next: '\\"//not a comment' }), '// note'];
  await checkLines('.vscode/settings.json', lines, [[2, 'comment']]);
});

property('literal-comment-boundaries: line-oriented formats', async tc => {
  const path = tc.draw(g.sampledFrom(['cloud.tftpl', '.gitignore', 'hosts.ini', 'ansible.cfg', python]));
  const header = path === python ? '#!/usr/bin/python3' : '#cloud-config';
  const lines = path === python ? [header] : [];
  const expected = [];
  for (const token of tc.draw(g.arrays(g.sampledFrom(['url', 'prose', 'semi', 'header', 'blank'])))) {
    const suffix = tc.draw(word);
    const text = { url: `# http://example.org/${suffix}`, prose: `# note${suffix}`,
      semi: path === python ? `x = ';${suffix}'` : `; note${suffix}`, header, blank: '' }[token];
    lines.push(text);
    const allowedHeader = path.endsWith('.tftpl') && lines.length === 1;
    if (token === 'prose' || (token === 'header' && !allowedHeader)
        || (token === 'semi' && /\.(ini|cfg)$/.test(path))) expected.push([lines.length, 'comment']);
  }
  await checkLines(path, lines, expected);
});

property('line-policy-scope', async tc => {
  const path = tc.draw(g.sampledFrom(['README.md', 'a.yaml', 'config/ast-grep/tests/a.yml',
    'config/ast-grep/rules/a.yml', 'scripts/check-comments.py', 'prek.toml']));
  const exempt = ['scripts/check-comments.py', 'prek.toml'].includes(path);
  const expected = [];
  const lines = [];
  const words = ['TO' + 'DO', 'FIX' + 'ME', 'XX' + 'X'];
  for (const token of tc.draw(g.arrays(g.sampledFrom(['link', 'number', 'next', 'none', 'directive'])))) {
    const marker = tc.draw(g.sampledFrom(words));
    const issue = tc.draw(g.integers({ minValue: 1 }));
    const url = `https://example.org/${issue}`;
    if (token === 'directive') {
      lines.push('ast-grep-' + 'ignore');
      if (!exempt && !path.startsWith('config/ast-grep/')) expected.push([lines.length, 'suppression']);
    } else {
      lines.push(`${marker}: note ${token === 'link' ? url : token === 'number' ? `#${issue}` : ''}`);
      if (!exempt && !path.includes('/tests/') && ['next', 'none'].includes(token)) {
        expected.push([lines.length, 'unlinked']);
      }
      if (token === 'next') lines.push(url);
    }
  }
  const errors = await observe('policy', { path, content: lines.join('\n') });
  assert.deepEqual(errors.map(error => {
    assert.ok(error.startsWith(`${path}:`));
    return [Number(error.split(':')[1]), error.includes('suppression') ? 'suppression' : 'unlinked'];
  }), expected);
});
