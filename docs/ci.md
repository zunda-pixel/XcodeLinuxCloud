# CI

[`ci.yml`](../.github/workflows/ci.yml) runs for every pull request and for every commit on `main`.

| Job | Runner | Checks |
| --- | --- | --- |
| Format | Ubuntu, Swift container | `swift format lint --strict` |
| Linux | Ubuntu, Swift container | Swift version, build, and tests |
| macOS | GitHub's runner with Xcode 27 | Build and tests |
| Workflows | Ubuntu | `actionlint`, `zizmor`, and the list of allowed runners |
| Required checks | Ubuntu | Succeeds only if all the others did |

CI checks the Swift package. It does not use an iPhone, go-ios, `usbmuxd`, or a signing certificate. A device test needs the owner's PC and is recorded by hand in the pull request.

## Security

- Every runner belongs to GitHub. The home PC must never be one, because anybody can open a pull request. A pull request can change the workflow and the check of allowed runners. What protects the PC is that no self-hosted runner is registered.
- The token can only read the repository, and the checkout does not keep it. There are no secrets.
- Actions are pinned to commits, the Swift image to a digest, and the two downloaded tools to SHA-256 digests.

## Updates

- **Dependabot** proposes new versions of actions and Swift packages once a week, seven days after their release at the earliest. Its pull requests are untrusted like any other. The owner approves them before they are merged or run on the PC. Alerts and pull requests for security updates are a separate setting of the repository.
- **Swift:** change [`.swift-version`](../.swift-version) and the image in `ci.yml` together. The Linux job fails if they differ. Dependabot does not update the image.
- **actionlint and zizmor:** change the version and the digest in `ci.yml` by hand.

## Review gates

GitHub can enforce only part of the rules in [Review and merge](../AGENTS.md#review-and-merge).

| Gate | Who checks it |
| --- | --- |
| CI | GitHub, if a ruleset for `main` requires "Required checks". Otherwise the person who merges |
| Changes to CI itself | The person who merges. A pull request can turn every job into one that does nothing, so a green check proves little if it changes `.github/` |
| No direct pushes to `main` | GitHub, if such a ruleset is active. Otherwise everybody follows the rule |
| Independent review and security review | The person who merges. The pull request records the results |
| Codex review of the latest commit | The person who merges, from the summary comment of Codex |

This command shows whether a ruleset is active:

```sh
gh api repos/zunda-pixel/XcodeLinuxCloud/rulesets
```

[`CODEOWNERS`](../.github/CODEOWNERS) requests a review from the owner. GitHub does not let anybody approve their own pull request, so a ruleset must not require an approval while the owner is the only maintainer.
