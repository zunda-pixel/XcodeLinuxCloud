# Contributing

[AGENTS.md](AGENTS.md) holds the full development, review, and security rules. They apply to people and coding agents alike. This page is the short version.

## Before you start

1. Pick an issue whose blockers are closed. Its Dependencies section lists them.
2. Search open issues and PRs for overlapping work.
3. For a new dependency or a change to the architecture, agree on an ADR first.

## Make a change

1. Branch from `main` with a prefix such as `feature/`, `fix/`, `docs/`, or `chore/`. Nobody pushes to `main` directly.
2. Keep the change to one issue. Add tests that describe the expected behavior.
3. Run the checks:

   ```sh
   swift build
   swift test
   swift format lint --strict --recursive --parallel Package.swift Sources Tests
   ```

   `swift format --in-place --recursive Package.swift Sources Tests` fixes most formatting findings.
4. Open a PR and fill in every section of the template. List anything you did not run.

These checks cover the Swift package only. A change to device support also needs a run on a physical device. The maintainer does that after reviewing the exact commit. A passing package test does not show that an iOS app builds or runs.

## Review and merge

The maintainer arranges an independent review and a Codex review, and squash merges the PR when Codex has reviewed the latest commit, no finding is open, and required CI passes. There is no CI yet, so the maintainer approves each merge based on local checks. See [Review and merge](AGENTS.md#review-and-merge).

Code from an outside PR does not run on the maintainer's PC or iPhone until the maintainer has reviewed that commit and approved running it. A new push needs a new approval.

## Language and license

Write documentation, issues, PRs, and commit messages in English. Contributions are licensed under the [Apache License 2.0](LICENSE).
