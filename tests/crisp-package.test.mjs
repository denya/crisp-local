import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, mkdtempSync, rmSync, mkdirSync, writeFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

const read = file => readFileSync(new URL('../' + file, import.meta.url), 'utf8');
const pkg = name => read('packaging/pkg/' + name);

test('upgrade requires a closed app before payload replacement, including CLI installs', () => {
  assert.match(pkg('distribution.xml'), /<must-close><app id="app\.crisp-local\.menubar"\/><\/must-close>/);
  assert.match(read('scripts/package-release.sh'), /component app .*--scripts "\$WORK\/app-scripts"/);
  for (const [status, expected] of [[0, 1], [1, 0], [2, 1]]) {
    const script = 'pgrep() { return ' + status + '; }\n' + pkg('preinstall');
    assert.equal(spawnSync('/bin/sh', ['-c', script]).status, expected);
  }
});

test('postinstall rejects a damaged driver and leaves other HAL drivers untouched', t => {
  const root = mkdtempSync(join(tmpdir(), "Crisp's test "));
  t.after(() => rmSync(root, {recursive: true, force: true}));
  const hal = join(root, 'HAL');
  const driver = join(hal, 'CrispVirtualAudio.driver');
  const other = join(hal, 'OtherVirtualAudio.driver');
  mkdirSync(other, {recursive: true});
  const script = pkg('postinstall')
    .replaceAll('=/Library/Audio/Plug-Ins/HAL/', '="$HAL"/')
    .replaceAll('/Applications/Crisp.app', '"$APP"')
    .replaceAll('launchctl asuser "$uid" sudo -u "#$uid"', 'echo alias');
  assert.ok(!script.includes('sudo') && !script.includes('/Library/') && !script.includes('/Applications/'));
  const app = join(root, 'Crisp.app');
  mkdirSync(join(app, 'Contents/Helpers'), {recursive: true});
  for (const side of ['mic', 'speaker']) writeFileSync(join(app, 'Contents/Helpers/crisp-' + side + '-alias'), '', {mode: 0o700});
  const run = status => spawnSync('/bin/sh', ['-c', [
    'codesign() { return "$SIGN"; }', 'chown() { :; }', 'chmod() { :; }',
    'stat() { echo 501; }', 'killall() { echo reload; }', script
  ].join('\n')], {encoding: 'utf8', env: {HAL: hal, APP: app, SIGN: String(status)}});
  assert.notEqual(run(0).status, 0);
  mkdirSync(driver);
  assert.notEqual(run(1).status, 0);
  assert.ok(existsSync(other));
  const ok = run(0);
  assert.equal(ok.status, 0, ok.stderr);
  assert.ok(existsSync(other) && existsSync(driver));
  assert.equal(ok.stdout.match(/crisp-(mic|speaker)-alias remove/g)?.length, 2);
  assert.ok(ok.stdout.endsWith('reload\n'));
});

test('uninstaller scopes helpers to installed app, forgets receipts, and keeps data by default', () => {
  const script = pkg('uninstall-crisp.sh');
  assert.match(script, /0:\) purge=no/);
  assert.match(script, /if \[ "\$purge" = yes \]; then\s+rm -rf "\$data"/);
  assert.match(script, /pkill -u "\$uid" -f '\^\/Applications\/Crisp.*Helpers\/crisp-df-native/);
  assert.match(script, /pkgutil --forget app\.crisp-local\.menubar\.pkg/);
  assert.match(script, /pkgutil --forget app\.crisp-local\.driver\.pkg/);
  assert.ok(script.indexOf('"$helper" remove') < script.indexOf('rm -rf /Applications/Crisp.app'));
  for (const file of ['preinstall', 'postinstall', 'uninstall-crisp.sh']) {
    assert.equal(spawnSync('/bin/sh', ['-n'], {input: pkg(file)}).status, 0);
  }
});
