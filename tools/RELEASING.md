# GitHub releases

The release workflow follows vscode-r-console's development/tag model.
It publishes release notes without attaching package builds.

- A push or merge to `main` updates the `development` tag and a GitHub
  prerelease titled **anotherSAS7bdat Development Build** only when the first
  NEWS heading contains **Unreleased** and its section has notes. A manual
  run on `main` follows the same rule. Otherwise, development publication
  is skipped. Development releases are not marked as latest.
- A pushed tag such as `v0.1.0` publishes a stable GitHub release. Its commit
  must be reachable from `main`, and its version must match `DESCRIPTION`.
  Manual runs from other branches or tags are rejected.
- Both paths run the existing R-CMD-check workflow before publishing.
  A development run is skipped if a newer commit has reached `main`.

Development release notes are labelled **Unreleased**. They use the body of
the first section in `NEWS.md`, headed for example `# Unreleased` or
`# anotherSAS7bdat (Unreleased)`. A versioned heading such as
`# anotherSAS7bdat 0.1.0` does not trigger a development release. The release
heading and date are omitted from the extracted notes.

Stable release notes come only from the matching versioned section, such
as `# anotherSAS7bdat 0.1.0`. The workflow does not change `DESCRIPTION` or
rewrite `NEWS.md`; prepare those files in the release PR.

After merging that PR into `main`, create and push the version tag:

```sh
git switch main
git pull --ff-only
git tag v0.1.0
git push origin v0.1.0
```

The workflow creates the GitHub release and copies its notes from `NEWS.md`.
No manually created GitHub release or uploaded package file is needed.

Run the release guard and note-selection tests locally with:

```sh
node --test tools/prepare-release.test.cjs
```
