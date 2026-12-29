# CI

[`ci.yml`](../.github/workflows/ci.yml) runs for every pull request and for every push to `main`. For a pull request from outside, GitHub waits until the owner allows the run.

| Job | Runner | Checks |
| --- | --- | --- |
| Format | Ubuntu, Swift container | `swift format lint --strict` |
| Linux | Ubuntu, Swift container | Swift version, build, and tests, one after another because the machine is slow |
| Installation | Ubuntu | [`test-installation`](../services/test-installation): installs the [services](installation.md) for real with a release build, breaks the isolation, and removes everything. It also connects to `gs.apple.com`, to check that the setup of the iPhone can reach only that server |
| Workflows | Ubuntu | `actionlint`, `zizmor`, and the list of allowed runners |
| Required checks | Ubuntu | Succeeds only if all the others did |

CI checks the Swift package on Linux. It does not cover [macOS](#macos), and it does not use an iPhone or a signing certificate. The installation uses the real go-ios and `usbmuxd`, but without a device. A device test needs the owner's PC and is recorded by hand in the pull request.

The tests run with the shared Swift runtime, but the owner installs programs that contain it. Swift Testing has no static library, so the tests cannot be built the same way. A problem that only the installed programs have can stay unnoticed ([issue #71](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/71)).

## Security

- Every runner belongs to GitHub. The home PC must never be one, because anybody can open a pull request. A pull request can change the workflow and the check of allowed runners. What protects the PC is that no self-hosted runner is registered.
- The token can only read the repository, and the checkout does not keep it. There are no secrets.
- Actions are pinned to commits, the Swift image to a digest, and the three downloaded tools to SHA-256 digests. `usbmuxd` comes from Ubuntu's signed archive in its current version.

## Updates

- **Dependabot** proposes new versions of actions and of the Swift packages in `Package.swift` once a week, seven days after their release at the earliest. Its pull requests are untrusted like any other. The owner approves them before they are merged or run on the PC. Fixes for known vulnerabilities do not wait seven days.
- **Swift:** change [`.swift-version`](../.swift-version), and the tag and digest of the image in the three Swift jobs of `ci.yml`. Docker uses the digest and ignores the tag. The Linux job fails if the version or one of the images differs. Dependabot does not update the image. This command prints the digest of a tag:

  ```sh
  docker buildx imagetools inspect swift:6.4.4-resolute
  ```
- **actionlint, zizmor, and go-ios:** change the version and the digest in `ci.yml` by hand.

## macOS

CI had a macOS job on GitHub's free runner with Xcode 27, but GitHub often assigned no machine to it. Of its eleven attempts, three ran, five got no machine within 15 minutes, and a newer push cancelled three while they waited. The job was required, so it blocked merges. The owner decided on 2026-12-25 to remove it. [Issue #28](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/28) brings it back when a free runner works.

Until then, a change is not verified on macOS unless somebody ran the tests on a Mac. Say so in the pull request.

## Review gates

GitHub can enforce only part of the rules in [Review and merge](../AGENTS.md#review-and-merge).

| Gate | Who checks it |
| --- | --- |
| CI | GitHub. The ruleset "Protect main" requires "Required checks" |
| Changes to CI itself | The person who merges. A pull request can turn every job into one that does nothing, so a green check proves little if it changes `.github/` |
| No direct pushes to `main` | GitHub, through the same ruleset. It applies to the owner too |
| Independent review and security review | The person who merges. The pull request records the results |
| Codex review of the latest commit | The person who merges, from the summary comment of Codex |

The owner approved these settings on 2026-12-25:

- The ruleset "Protect main" blocks direct pushes, force pushes, and deletion. It requires a pull request, a squash merge, and "Required checks". A branch does not have to be up to date with `main`, so look at the run on `main` after each merge.
- CI for a pull request from outside waits until the owner allows it.
- Only actions made by GitHub or by the owner can run, and only when they are pinned to a commit.
- Dependabot reports vulnerable packages and opens pull requests that fix them.

These commands show the current state:

```sh
gh api repos/zunda-pixel/XcodeLinuxCloud/rules/branches/main
gh api repos/zunda-pixel/XcodeLinuxCloud/actions/permissions
gh api repos/zunda-pixel/XcodeLinuxCloud/actions/permissions/selected-actions
gh api repos/zunda-pixel/XcodeLinuxCloud/actions/permissions/fork-pr-contributor-approval
gh api repos/zunda-pixel/XcodeLinuxCloud/automated-security-fixes
```

[`CODEOWNERS`](../.github/CODEOWNERS) requests a review from the owner. GitHub does not let anybody approve their own pull request, so a ruleset must not require an approval while the owner is the only maintainer.
