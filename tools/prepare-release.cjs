const fs = require('node:fs');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

function newsSections(text) {
  const sections = [];
  for (const line of text.split(/\r?\n/)) {
    const heading = /^# ([^#].*?)\s*$/.exec(line);
    if (heading) sections.push({ heading: heading[1], lines: [] });
    else if (sections.length) sections.at(-1).lines.push(line);
  }
  return sections.map(({ heading, lines }) => ({ heading, body: lines.join('\n').trim() }));
}

function prepareRelease({ cwd, event, ref, repository }) {
  const development = ref === 'refs/heads/main';
  if (!['push', 'workflow_dispatch'].includes(event) ||
      (event === 'workflow_dispatch' && !development) ||
      (!development && !/^refs\/tags\/v\d+\.\d+\.\d+$/.test(ref))) {
    throw new Error('Use a push to main, a vX.Y.Z tag, or a manual run on main.');
  }
  const git = (...args) => execFileSync('git', args, { cwd, encoding: 'utf8' }).trim();
  const head = git('rev-parse', 'HEAD');
  const main = git('rev-parse', 'refs/remotes/origin/main');
  if (development && head !== main) return { publish: false };
  if (!development) {
    if (head !== git('rev-parse', `${ref}^{commit}`)) {
      throw new Error('The checkout does not match the release tag.');
    }
    if (spawnSync('git', ['merge-base', '--is-ancestor', head, main], { cwd }).status !== 0) {
      throw new Error('Release tags must target a commit on main.');
    }
  }

  const description = fs.readFileSync(path.join(cwd, 'DESCRIPTION'), 'utf8');
  const pkg = /^Package:\s*(\S+)\s*$/m.exec(description)?.[1];
  const version = /^Version:\s*(\S+)\s*$/m.exec(description)?.[1];
  if (!pkg || !version) throw new Error('DESCRIPTION must contain Package and Version.');
  const sections = newsSections(fs.readFileSync(path.join(cwd, 'NEWS.md'), 'utf8'));
  if (development) {
    const unreleased = sections[0];
    if (!unreleased?.body || !/\bunreleased\b/i.test(unreleased.heading)) {
      return { publish: false };
    }
    return {
      publish: true, tag: 'development', name: `${pkg} Development Build`,
      prerelease: true, latest: 'false', body: `## Unreleased\n\n${unreleased.body}\n`,
    };
  }

  const tag = ref.slice('refs/tags/'.length);
  if (tag !== `v${version}`) throw new Error(`Tag ${tag} does not match DESCRIPTION version ${version}.`);
  const section = sections.find(({ heading }) => heading === `${pkg} ${version}`);
  if (!section?.body) throw new Error(`NEWS.md must contain release notes under '# ${pkg} ${version}'.`);
  return {
    publish: true, tag, name: `${pkg} ${tag}`, prerelease: false, latest: 'legacy',
    body: `${section.body}\n\nFull changelog: https://github.com/${repository}/blob/${tag}/NEWS.md\n`,
  };
}

if (require.main === module) {
  try {
    const release = prepareRelease({
      cwd: process.cwd(), event: process.env.GITHUB_EVENT_NAME,
      ref: process.env.GITHUB_REF, repository: process.env.GITHUB_REPOSITORY,
    });
    const output = [`publish=${release.publish}`];
    if (release.publish) {
      const notes = path.join(process.env.RUNNER_TEMP, 'release-notes.md');
      fs.writeFileSync(notes, release.body);
      for (const key of ['tag', 'name', 'prerelease', 'latest']) output.push(`${key}=${release[key]}`);
      output.push(`notes=${notes}`);
      console.log(`Prepared ${release.tag} release notes.`);
    } else console.log('Skipping development release.');
    fs.appendFileSync(process.env.GITHUB_OUTPUT, `${output.join('\n')}\n`);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}

module.exports = { prepareRelease };
