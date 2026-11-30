import { spawnSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const apiDirectory = join(root, 'services', 'api');
const suites = [
  { name: 'API', cwd: apiDirectory, directory: join(apiDirectory, 'test'), suffix: '.test.js' },
];

// Enumerate explicitly so Windows and Unix run the same files without shell globbing.
// Only tests run here; launchers, Spotify setup and release builds are separate actions.
for (const suite of suites) {
  const files = readdirSync(suite.directory, { withFileTypes: true })
    .filter(entry => entry.isFile() && entry.name.endsWith(suite.suffix))
    .map(entry => join(suite.directory, entry.name))
    .sort();
  if (!files.length) {
    console.error(`No ${suite.name} tests found.`);
    process.exitCode = 1;
    break;
  }
  console.log(`\n${suite.name}: ${files.length} test files`);
  const result = spawnSync(process.execPath, ['--test', ...files], {
    cwd: suite.cwd,
    stdio: 'inherit',
    windowsHide: true,
  });
  if (result.error || result.signal || result.status !== 0) {
    console.error(`${suite.name} checks failed${result.error ? `: ${result.error.message}` : result.signal ? ` (${result.signal})` : ''}.`);
    process.exitCode = result.status || 1;
    break;
  }
}
