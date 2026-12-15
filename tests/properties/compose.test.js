import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { Database, test as hegel } from '@hegeldev/hegel';
import * as gen from '@hegeldev/hegel/generators';

const repo = fileURLToPath(new URL('../../', import.meta.url));
const drift = 'scripts/check-portainer-drift.sh';
const mounts = join(repo, 'tests/docker-mounts.sh');
const inventoryOK = 'Portainer stack inventory covers every application Compose file.\n';
const mountsOK = 'Docker NFS rslave and Portainer bind-mount hygiene checks passed.\n';
const id = gen.integers({ minValue: 0 });
const syntax = gen.sampledFrom(['short', 'long']);
const stackPath = (name) => `docker/${name}/compose.yml`;
const row = (name) => ({ name, compose_path: stackPath(name) });

function property(name, check) {
  test(name, () => hegel((tc) => check(tc, assert.deepStrictEqual), {
    database: Database.disabled,
    derandomize: true,
    testCases: 100,
    stopOnFirstFailure: false,
  }));
}

function inTempTree(run) {
  const root = mkdtempSync(join(realpathSync(tmpdir()), 'compose-property-'));
  const write = (path, data, options) => {
    const file = join(root, path);
    mkdirSync(dirname(file), { recursive: true });
    // JSON is accepted by yq as YAML, and preserves missing fields and literal strings.
    writeFileSync(file, typeof data === 'string' ? data : JSON.stringify(data), options);
  };
  try {
    return run(root, write);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

function bash(root, script, args, env = {}) {
  const { status, signal, stdout, stderr, error } = spawnSync('bash', [script, ...args], {
    cwd: root,
    env: { ...process.env, LC_ALL: 'C', TMPDIR: root, ...env },
    encoding: 'utf8',
  });
  if (error) throw error;
  assert.equal(signal, null);
  return { status, stdout, stderr };
}

function checkInventory(stacks, files, { directories = [], labels } = {}) {
  return inTempTree((root, write) => {
    mkdirSync(join(root, 'scripts'));
    copyFileSync(join(repo, drift), join(root, drift));
    write('docker/portainer-stacks.yaml', { stacks });
    for (const path of files) write(path, { services: {} });
    for (const path of directories) mkdirSync(join(root, path), { recursive: true });
    const env = { PATH: `${join(root, 'bin')}:${process.env.PATH}` };
    if (!labels) {
      write('bin/docker', '#!/usr/bin/env bash\nexit 97\n', { mode: 0o700 });
      return bash(root, drift, ['--source-only'], env);
    }
    write('labels', `${labels.join('\n')}\n`);
    write('bin/docker', `#!/usr/bin/env bash
set -eu
[[ $# == 3 && $1 == ps && $2 == --format && $3 == '{{.Label "com.docker.compose.project"}}' ]] || exit 97
printf 'called\n' >> docker.calls
cat labels
`, { mode: 0o700 });
    const result = bash(root, drift, [], env);
    assert.equal(readFileSync(join(root, 'docker.calls'), 'utf8'), 'called\n');
    return result;
  });
}

property('inventory-path-difference', (tc, expectResult) => {
  const states = tc.draw(gen.arrays(gen.sampledFrom(['paired', 'removed', 'inventory-only', 'file-only'])), 'states');
  const prefix = tc.draw(id, 'prefix');
  // Bound the number of filesystem writes, not the generator's collection size.
  const entries = states.slice(0, 8).map((state, i) => ({ state, ...row(`app-${prefix}-${i}`) }));
  const rows = entries.filter(({ state }) => state === 'paired' || state === 'inventory-only');
  const files = entries.filter(({ state }) => state === 'paired' || state === 'file-only');
  const inventory = tc.draw(gen.permutations(rows), 'inventoryOrder').map(({ name, compose_path }) => ({ name, compose_path }));
  const filePaths = tc.draw(gen.permutations(files), 'fileOrder').map(({ compose_path }) => compose_path);
  const section = (state, heading) => {
    const paths = entries.filter((entry) => entry.state === state).map((entry) => entry.compose_path).sort();
    return paths.length ? `${heading}:\n${paths.join('\n')}\n` : '';
  };
  const diff = section('inventory-only', 'Inventory paths without Compose files')
    + section('file-only', 'Application Compose files missing from inventory');
  expectResult(checkInventory(inventory, [...filePaths, stackPath('init'), stackPath('fixtures'), 'docker/app/fixtures/compose.yml']), {
    status: diff ? 1 : 0, stdout: diff || inventoryOK, stderr: '',
  });
});

property('inventory-row-integrity', (tc, expectResult) => {
  const prefix = tc.draw(id, 'prefix');
  const otherRows = tc.draw(gen.arrays(id), 'otherRows').slice(0, 6).map((value, i) => row(`other-${i}-${value}`));
  const stacks = [row(`app-a-${prefix}`), row(`app-b-${prefix}`), ...otherRows];
  const field = tc.draw(gen.sampledFrom(['name', 'compose_path']), 'field');
  const edit = tc.draw(gen.sampledFrom(['valid', 'missing', 'empty', 'duplicate']), 'edit');
  const driftPresent = tc.draw(gen.booleans(), 'driftPresent');
  const files = stacks.map((stack) => stack.compose_path);
  if (driftPresent) files.shift();
  const order = tc.draw(gen.permutations(stacks), 'rowOrder');
  const edited = stacks[0];
  let diagnostic = '';
  if (edit === 'missing' || edit === 'empty') {
    if (edit === 'missing') delete edited[field];
    else edited[field] = '';
    diagnostic = 'ERROR: every inventory stack must have a name and compose_path\n';
  } else if (edit === 'duplicate') {
    edited[field] = stacks[1][field];
    diagnostic = `ERROR: duplicate inventory ${field === 'name' ? 'names' : 'paths'}:\n${edited[field]}\n`;
  }
  expectResult(checkInventory(order, files), diagnostic
    ? { status: 2, stdout: '', stderr: diagnostic }
    : driftPresent
      ? { status: 1, stdout: `Inventory paths without Compose files:\n${stackPath(`app-a-${prefix}`)}\n`, stderr: '' }
      : { status: 0, stdout: inventoryOK, stderr: '' });
});

function checkMounts(stacks, inspect = (result) => result) {
  return inTempTree((root, write) => {
    if (stacks) {
      mkdirSync(join(root, 'docker'));
      for (const [name, services] of Object.entries(stacks)) {
        write(stackPath(name), typeof services === 'string' ? services : { services });
      }
    }
    return inspect(bash(root, mounts, ['--root', root]), root);
  });
}

function volume(form, source, target, readOnly, type = 'bind', propagation) {
  return form === 'short' ? `${source}:${target}${readOnly ? ':ro' : ':rw'}` : {
    type, source, target, read_only: readOnly,
    bind: propagation === undefined ? undefined : { propagation },
  };
}

function mountResult(diagnostics) {
  return diagnostics.length
    ? { status: 1, stdout: '', stderr: `${diagnostics.join('\n')}\n` }
    : { status: 0, stdout: mountsOK, stderr: '' };
}

property('nfs-bind-propagation', (tc, expectResult) => {
  const suffix = tc.draw(id, 'suffix');
  const owner = tc.draw(gen.sampledFrom(['init', `app-${suffix}`]), 'owner');
  const service = `consumer-${suffix}`;
  const category = tc.draw(gen.sampledFrom(['nfs', 'near-prefix', 'mount-root', 'local']), 'sourceCategory');
  const source = { nfs: `/mnt/media-${suffix}`, 'near-prefix': `/mnt-local/media-${suffix}`, 'mount-root': '/mnt', local: `/srv/media-${suffix}` }[category];
  const form = tc.draw(syntax, 'form');
  const propagation = form === 'long' ? tc.draw(gen.sampledFrom([undefined, 'rslave', 'private', 'rshared', '']), 'propagation') : undefined;
  const readOnly = tc.draw(gen.booleans(), 'readOnly');
  const aliased = tc.draw(gen.booleans(), 'aliased');
  const valid = volume('long', `/mnt/control-${suffix}`, '/control', true, 'bind', 'rslave');
  const focus = volume(form, source, '/focus', readOnly, 'bind', propagation);
  const volumes = tc.draw(gen.permutations([valid, focus, `/srv/cache-${suffix}:/cache`]), 'volumes');
  const label = `${owner}/${service}`;
  const diagnostics = [];
  if (category === 'nfs') {
    if (form === 'short') {
      diagnostics.push(`${label}: NFS bind '${source}' must use long syntax (type: bind) with bind.propagation: rslave`);
    } else if (propagation !== 'rslave') {
      diagnostics.push(`${label}: NFS bind '${source}' must set bind.propagation: rslave (got '${propagation || 'unset'}')`);
    }
  }
  const compose = aliased ? `x-mounts: &mounts ${JSON.stringify(volumes)}
services:
  ${service}:
    volumes: *mounts
  control:
    volumes: ${JSON.stringify([valid])}
` : { [service]: { volumes }, control: { volumes: [valid] } };
  expectResult(checkMounts({ [owner]: compose }), mountResult(diagnostics));
});

for (const kind of ['missing', 'volume']) {
  property(`nfs-bind-propagation: ${kind} type`, (tc, expectResult) => {
    const source = `/mnt/media-${tc.draw(id)}`;
    const owner = tc.draw(gen.sampledFrom(['app', 'init']));
    const propagation = tc.draw(gen.sampledFrom(['rslave', undefined, 'private', 'rshared', '']));
    const mount = volume('long', source, '/data', tc.draw(gen.booleans()), kind, propagation);
    if (kind === 'missing') delete mount.type;
    const volumes = tc.draw(gen.permutations([mount, 'cache:/cache']));
    const actual = checkMounts({ [owner]: { svc: { volumes } } });
    expectResult({
      rejected: actual.status !== 0,
      stdout: actual.stdout,
      identifiesMount: actual.stderr.split('\n').some(line =>
        line.includes(`${owner}/svc:`) && line.includes(source)),
    }, { rejected: true, stdout: '', identifiesMount: true }, JSON.stringify(actual));
  });
}

property('checkout-bind-ownership', (tc, expectResult) => {
  const revision = tc.draw(id, 'revision');
  const app = `app-${revision}`;
  const service = `reader-${revision}`;
  const form = tc.draw(syntax, 'form');
  // A bare relative path is unambiguously a bind only with an explicit type.
  const category = tc.draw(gen.sampledFrom([
    'dot', 'parent', 'dot-path', 'parent-path', 'absolute', form === 'long' ? 'bare' : 'named',
  ]), 'sourceCategory');
  const source = {
    dot: '.', parent: '..', 'dot-path': `./rev-${revision}`, 'parent-path': `../rev-${revision}`,
    absolute: `/srv/portainer/portainer-compose-unpacker/stacks/rev-${revision}`,
    bare: `rev-${revision}/settings.yml`, named: `rev-${revision}`,
  }[category];
  const readOnly = tc.draw(gen.booleans(), 'readOnly');
  const control = { volumes: ['cache:/cache', volume('long', 'settings', '/settings', true, 'volume')] };
  const focus = volume(form, source, '/focus', readOnly);
  const volumes = tc.draw(gen.permutations([...control.volumes, focus]), 'volumes');
  const services = { [service]: { volumes }, control };
  const relative = category !== 'absolute' && category !== 'named';
  const diagnostics = relative ? [
    `${app}/${service}: relative bind '${source}' breaks when Portainer reclones the Git stack; use inline configs or a stable read-only bind under /srv/portainer/portainer-compose-unpacker/stacks`,
  ] : [];
  expectResult(checkMounts({ init: services, [app]: services }), mountResult(diagnostics));
});

property('inventory-file-kind', (tc, expectResult) => {
  const suffix = tc.draw(id, 'suffix');
  const asDirectory = tc.draw(gen.booleans(), 'asDirectory');
  const inventoried = tc.draw(gen.booleans(), 'inventoried');
  const candidate = row(`candidate-${suffix}`);
  const keeper = row(`keeper-${suffix}`);
  const inventory = tc.draw(gen.permutations(inventoried ? [candidate, keeper] : [keeper]), 'inventoryOrder');
  const path = candidate.compose_path;
  const files = asDirectory ? [keeper.compose_path] : [keeper.compose_path, path];
  const directories = asDirectory ? [path] : [];
  const diff = inventoried === asDirectory
    ? `${inventoried ? 'Inventory paths without Compose files' : 'Application Compose files missing from inventory'}:\n${path}\n`
    : '';
  expectResult(checkInventory(inventory, files, { directories }), {
    status: diff ? 1 : 0, stdout: diff || inventoryOK, stderr: '',
  });
});

function scanError(stacks, path) {
  return checkMounts(stacks, ({ status, stdout, stderr }, root) => ({
    rejected: status !== 0,
    stdout,
    reportsPath: stderr.includes(join(root, path)),
  }));
}

const scanRejected = { rejected: true, stdout: '', reportsPath: true };
test('mount-scan-completeness: missing docker root', () => {
  assert.deepEqual(scanError(null, 'docker'), scanRejected);
});

property('mount-scan-completeness: malformed YAML', (tc, expectResult) => {
  const stack = `app-${tc.draw(id, 'suffix')}`;
  const control = { svc: { volumes: ['/srv/config:/config:ro'] } };
  const broken = tc.draw(gen.sampledFrom(['services: [', 'services: {', 'services: [\n  x: ] ]']));
  if (tc.draw(gen.booleans())) {
    expectResult(scanError({ control, [stack]: `${broken}\n` }, stackPath(stack)), scanRejected);
  } else {
    expectResult(checkMounts({ control, [stack]: control }), mountResult([]));
  }
});

property('running-project-difference', (tc, expectResult) => {
  const suffix = tc.draw(id, 'suffix');
  const projects = tc.draw(gen.arrays(gen.sampledFrom(['running', 'stopped', 'extra', 'absent'])), 'projects')
    .slice(0, 8).map((state, i) => ({ state, ...row(`project-${suffix}-${i}`) }));
  const inventory = projects.filter(({ state }) => state === 'running' || state === 'stopped')
    .map(({ name, compose_path }) => ({ name, compose_path }));
  const running = projects.filter(({ state }) => state === 'running' || state === 'extra');
  const labels = tc.draw(gen.permutations([
    '', ' \t', 'init', 'init', ...running.flatMap(({ name }) => [name, name]),
  ]), 'labels');
  const section = (state, heading) => {
    const names = projects.filter((project) => project.state === state).map((project) => project.name).sort();
    return names.length ? `${heading}:\n${names.join('\n')}\n` : '';
  };
  const diff = section('stopped', 'Expected stacks without running containers')
    + section('extra', 'Unexpected running Compose projects');
  expectResult(checkInventory(inventory, inventory.map(({ compose_path }) => compose_path), { labels }), {
    status: diff ? 1 : 0,
    stdout: diff || 'Portainer application stack inventory matches running Compose projects.\n',
    stderr: '',
  });
});
