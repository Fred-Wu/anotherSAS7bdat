const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { test } = require('node:test');
const { prepareRelease } = require('./prepare-release.cjs');

function fixture(t) {
  const parent = fs.realpathSync(os.tmpdir());
  const cwd = fs.mkdtempSync(path.join(parent, 'anotherSAS7bdat-release-'));
  t.after(() => {
    const resolved = path.resolve(cwd);
    assert.equal(path.dirname(resolved), parent);
    assert.ok(path.basename(resolved).startsWith('anotherSAS7bdat-release-'));
    fs.rmSync(resolved, { recursive: true, force: true, maxRetries: 3 });
  });
  const git = (...args) => execFileSync('git', args, { cwd, encoding: 'utf8' }).trim();
  git('init', '--quiet', '--initial-branch=main');
  git('config', 'user.name', 'Release test');
  git('config', 'user.email', 'release-test@example.invalid');
  git('config', 'commit.gpgsign', 'false');
  git('config', 'tag.gpgsign', 'false');
  git('config', 'core.autocrlf', 'false');
  git('config', 'core.hooksPath', path.join(cwd, 'no-hooks'));
  fs.writeFileSync(path.join(cwd, 'DESCRIPTION'), 'Package: anotherSAS7bdat\nVersion: 0.1.0\n');
  fs.writeFileSync(path.join(cwd, 'NEWS.md'), [
    '# anotherSAS7bdat (Unreleased)', '', '## Added', '', '* Pending change.', '',
    '# anotherSAS7bdat 0.1.0', '', '## Fixed', '', '* Release fix.', '',
    '# anotherSAS7bdat 0.0.9', '', '* Older fix.', '',
  ].join('\n'));
  git('add', '.');
  git('commit', '--quiet', '-m', 'Initial release fixture');
  git('update-ref', 'refs/remotes/origin/main', 'HEAD');
  const prepare = (ref = 'refs/heads/main', event = 'push') => prepareRelease({
    cwd, ref, event, repository: 'Fred-Wu/anotherSAS7bdat',
  });
  return { cwd, git, prepare };
}

test('main publishes only unreleased notes as a development prerelease', t => {
  const { prepare } = fixture(t);
  for (const event of ['push', 'workflow_dispatch']) {
    const result = prepare('refs/heads/main', event);
    assert.equal(result.tag, 'development');
    assert.equal(result.prerelease, true);
    assert.equal(result.latest, 'false');
    assert.match(result.body, /^## Unreleased\n/);
    assert.match(result.body, /## Added\n\n\* Pending change\./);
    assert.doesNotMatch(result.body, /Release fix|Older fix|0\.1\.0/);
  }
});

test('main skips development publication unless the first NEWS heading says Unreleased', t => {
  const { cwd, prepare } = fixture(t);
  for (const news of [
    '# anotherSAS7bdat 0.1.0\n\n* Current fix.\n\n# anotherSAS7bdat 0.0.9\n\n* Older fix.\n',
    '# anotherSAS7bdat (development version)\n\n* Pending change.\n',
    '# anotherSAS7bdat 0.1.0\n\n* Unreleased appears only in the body.\n',
    '# anotherSAS7bdat 0.1.0\n\n* Released.\n\n# Unreleased\n\n* Stale section.\n',
  ]) {
    fs.writeFileSync(path.join(cwd, 'NEWS.md'), news);
    for (const event of ['push', 'workflow_dispatch']) {
      assert.deepEqual(prepare('refs/heads/main', event), { publish: false });
    }
  }
});

test('empty Unreleased notes do not fall back to a released section', t => {
  const { cwd, prepare } = fixture(t);
  fs.writeFileSync(path.join(cwd, 'NEWS.md'),
    '# Unreleased\n\n# anotherSAS7bdat 0.1.0\n\n* Released fix.\n');
  assert.deepEqual(prepare(), { publish: false });
});

test('Unreleased heading and CRLF notes are supported', t => {
  const { cwd, prepare } = fixture(t);
  fs.writeFileSync(path.join(cwd, 'NEWS.md'),
    '# Unreleased\r\n\r\n## Changed\r\n\r\n* Pending.\r\n\r\n# anotherSAS7bdat 0.1.0\r\n\r\n* Released.\r\n');
  assert.match(prepare().body, /## Changed\n\n\* Pending\./);
  assert.doesNotMatch(prepare().body, /Released/);
});

test('lightweight and annotated tags publish only matching version notes', async t => {
  for (const annotated of [false, true]) await t.test(annotated ? 'annotated' : 'lightweight', t => {
    const { git, prepare } = fixture(t);
    if (annotated) git('tag', '-a', 'v0.1.0', '-m', 'Release 0.1.0');
    else git('tag', 'v0.1.0');
    const result = prepare('refs/tags/v0.1.0');
    assert.equal(result.prerelease, false);
    assert.equal(result.tag, 'v0.1.0');
    assert.match(result.body, /## Fixed\n\n\* Release fix\./);
    assert.match(result.body, /blob\/v0\.1\.0\/NEWS\.md/);
    assert.doesNotMatch(result.body, /Pending change|Older fix|Unreleased/);
  });
});

test('a tag outside main is rejected', t => {
  const { cwd, git, prepare } = fixture(t);
  git('checkout', '--quiet', '-b', 'feature');
  fs.writeFileSync(path.join(cwd, 'feature.txt'), 'Not on main.\n');
  git('add', '.');
  git('commit', '--quiet', '-m', 'Feature only');
  git('tag', 'v0.1.0');
  assert.throws(() => prepare('refs/tags/v0.1.0'), /must target a commit on main/);
});

test('a version mismatch is rejected before release publication', t => {
  const { git, prepare } = fixture(t);
  git('tag', 'v0.2.0');
  assert.throws(() => prepare('refs/tags/v0.2.0'), /does not match DESCRIPTION/);
});

test('stable publication rejects missing versioned notes instead of using Unreleased', t => {
  const { cwd, git, prepare } = fixture(t);
  fs.writeFileSync(path.join(cwd, 'NEWS.md'), '# Unreleased\n\n* Not release notes.\n');
  git('tag', 'v0.1.0');
  assert.throws(() => prepare('refs/tags/v0.1.0'), /must contain release notes/);
});

test('manual runs on other branches or tags and invalid tag names are rejected', t => {
  const { prepare } = fixture(t);
  for (const [ref, event] of [
    ['refs/heads/feature', 'workflow_dispatch'],
    ['refs/tags/v0.1.0', 'workflow_dispatch'],
    ['refs/heads/feature', 'push'],
    ['refs/tags/v0.1.0-beta', 'push'],
    ['refs/heads/main', 'pull_request'],
  ]) assert.throws(() => prepare(ref, event), /manual run on main/);
});

test('a delayed development run cannot replace a newer main snapshot', t => {
  const { cwd, git, prepare } = fixture(t);
  const original = git('rev-parse', 'HEAD');
  git('tag', 'v0.1.0');
  fs.writeFileSync(path.join(cwd, 'newer.txt'), 'Newer main commit.\n');
  git('add', '.');
  git('commit', '--quiet', '-m', 'Advance main');
  git('update-ref', 'refs/remotes/origin/main', 'HEAD');
  git('checkout', '--quiet', '--detach', original);
  assert.deepEqual(prepare(), { publish: false });
  // A stable tag on an earlier main commit remains releasable.
  assert.equal(prepare('refs/tags/v0.1.0').publish, true);
});

test('the workflow CLI writes notes and publication outputs without remote changes', t => {
  const { cwd } = fixture(t);
  const output = path.join(cwd, 'github-output');
  execFileSync(process.execPath, [path.join(__dirname, 'prepare-release.cjs')], {
    cwd, env: { ...process.env, GITHUB_EVENT_NAME: 'push', GITHUB_REF: 'refs/heads/main',
      GITHUB_REPOSITORY: 'Fred-Wu/anotherSAS7bdat', RUNNER_TEMP: cwd, GITHUB_OUTPUT: output },
  });
  const outputs = fs.readFileSync(output, 'utf8');
  assert.match(outputs, /^publish=true\ntag=development\n/);
  assert.match(outputs, /\nprerelease=true\nlatest=false\nnotes=/);
  assert.match(fs.readFileSync(path.join(cwd, 'release-notes.md'), 'utf8'), /Pending change/);
});

test('the workflow CLI skips successfully without publication metadata or notes', t => {
  const { cwd } = fixture(t);
  fs.writeFileSync(path.join(cwd, 'NEWS.md'), '# anotherSAS7bdat 0.1.0\n\n* Released fix.\n');
  const output = path.join(cwd, 'github-output');
  execFileSync(process.execPath, [path.join(__dirname, 'prepare-release.cjs')], {
    cwd, env: { ...process.env, GITHUB_EVENT_NAME: 'push', GITHUB_REF: 'refs/heads/main',
      GITHUB_REPOSITORY: 'Fred-Wu/anotherSAS7bdat', RUNNER_TEMP: cwd, GITHUB_OUTPUT: output },
  });
  assert.equal(fs.readFileSync(output, 'utf8'), 'publish=false\n');
  assert.equal(fs.existsSync(path.join(cwd, 'release-notes.md')), false);
});
