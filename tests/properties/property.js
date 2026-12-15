import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { after, test } from 'node:test';
import { Database, testAsync } from '@hegeldev/hegel';

const python = spawn('python3', ['observe.py'], {
  cwd: import.meta.dirname,
  stdio: ['pipe', 'pipe', 'inherit'],
});
const responses = createInterface({ input: python.stdout })[Symbol.asyncIterator]();
after(() => python.stdin.end());

export async function observe(operation, data) {
  python.stdin.write(JSON.stringify([operation, data]) + '\n');
  const response = await responses.next();
  if (response.done) throw new Error('observe.py exited without a result');
  return JSON.parse(response.value);
}

export function property(name, check) {
  test(name, () => testAsync(check, { testCases: 2000, database: Database.disabled }));
}
