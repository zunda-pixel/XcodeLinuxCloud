# XcodeLinuxCloud agent guidelines

These rules apply to every contributor, human or agent. They adapt the shared guidance of two organizations with the same owner: `sauna-studio/.github` at `fedde10` and `twitter-studio/.github` at `11c3ff9` (read through its copy in `twitter-studio/notification-service`). This file is the source of truth here. Later changes there do not apply automatically.

In these documents, the owner and the maintainer are the same person, @zunda-pixel.

## Project

XcodeLinuxCloud offloads builds and tests for Apple platform apps to a self-hosted Linux PC and a physical iPhone. The MVP runs tests that a Mac built and signed. A Linux runner installs them on the iPhone through go-ios. See the [README](README.md) for the current state.

- Building Apple platform apps on Linux with xtool is an experiment. The MVP must not depend on it.
- Never bundle or redistribute Apple software, such as an SDK or a developer disk image. The owner authorized using a developer disk image on their own Linux PC, and an Apple SDK there only for the xtool experiment. Apple's agreements prohibit the use of the SDK and probably reach the disk image. [Licensing](docs/licensing.md) records this decision and its limits. Do not describe such use as permitted by Apple, and ask the owner before going beyond it.

## Workflow

1. Read the issue's acceptance criteria and dependencies, related PRs, and ADRs. Start only when nothing blocks the issue.
2. Write a short implementation plan. Record an important design decision or a new dependency in an ADR.
3. Implement the change while a separate agent with its own context reviews it. Reading your own work again does not count as a review. For an outside contribution, the maintainer arranges this review and any security review.
4. Add a separate security review when the change touches authentication, runner isolation, remote command execution, file transfer, archive extraction, signing, or CI permissions.
5. Check each finding against the code. Fix it, or record why you declined it.
6. Run the real build, tests, and any device check the issue needs. An AI review proves none of these.
7. Open a PR that follows [Review and merge](#review-and-merge).

Close an issue only when every acceptance criterion is met and verified. Open an issue for newly found work, and for every problem found in an external tool or library, with its version and the upstream report if one exists. Ask the owner before you post in another project. The maintainer adds it to [Project #11](https://github.com/users/zunda-pixel/projects/11) and records blockers as GitHub issue dependencies.

## Verified, implemented, unknown

Keep these three states apart in code, documentation, issues, and PRs:

- **Verified**: someone ran it. Give the command, the result, and the OS and tool versions.
- **Implemented**: the code exists but nobody ran it in the environment that matters. Tests against a fake device do not verify a real one.
- **Unknown**: nobody checked. Say so instead of guessing.

A skipped, missing, or failed check never counts as a pass.

## Code

- Use Swift 6 language mode with strict concurrency. Avoid `@unchecked Sendable` and `nonisolated(unsafe)`. Where one is unavoidable, explain why it is safe in a comment.
- Do not swallow errors. Keep test failures distinct from infrastructure errors, timeouts, and cancellations.
- Write tests with Swift Testing.
- Start a child process with an executable and an argument array. Never build a shell command from input.

Put each kind of information where it belongs:

- **Code** shows how.
- **Tests** show what behavior to expect.
- **Commit messages** explain why the change is needed.
- **Code comments** explain why not: the rejected alternative or the constraint to preserve.

## Checks

```sh
swift build
swift test
swift format lint --strict --recursive --parallel Package.swift Sources Tests
```

These check the Swift package. They say nothing about building or testing an iOS app. Run `actionlint` as well after changing a GitHub Actions workflow. [CI](docs/ci.md) runs all of these on Linux and also checks workflows with `zizmor`. It does not cover macOS, so list macOS as not verified in a PR unless somebody ran the tests on a Mac.

## Security

- Never put credentials, signing keys, certificates, tokens, device identifiers, or pairing records in code, logs, test fixtures, screenshots, issues, or PRs. Do not print them.
- Keep signing keys on the Mac. Store pairing records outside this repository, because `.gitignore` cannot match every file name they use.
- Do not expose a runner or the home network to the internet. Do not run a job that has not been authenticated.
- Never run code from an untrusted PR on the home PC or a physical device. That includes building it. Any PR not opened by the owner, or by an agent the owner is directing, is untrusted until the owner has reviewed that exact commit and approved running it. That includes Dependabot PRs. A new push makes it untrusted again.
- Never register the home PC or a physical device as a runner for public PR jobs.
- Treat transferred files and archives as untrusted input. Reject absolute paths, `..`, and links that leave the destination.
- The [threat model](docs/threat-model.md) lists the steps that need the owner's approval.
- Ask the owner before anything that costs money, widens permissions or token scopes, obtains credentials, or changes important OS or network settings.

## GitHub Actions

- Pin external actions to a full commit SHA with a version comment, and container images to a digest.
- Use only runners that GitHub hosts, and only sizes that cost nothing.
- Default to `permissions: contents: read`, and widen it per job only when needed. Set `persist-credentials: false` on `actions/checkout`.
- Never run untrusted PR code through `pull_request_target`.
- Pass values such as `${{ github.event.* }}` through `env:` instead of inserting them into `run:`.

## Workarounds

A workaround avoids a bug or limitation temporarily. A permanent design decision is not one. Before you merge a workaround:

1. Search for an existing issue. If there is none, open one with the Workaround form.
2. Record why it is needed, the upstream issue, and the condition for removing it.
3. Link the issue in a code comment next to the workaround.

Refer to the issue from the PR without a closing keyword. Close it only after the workaround is gone and the original problem has been retested.

## Git and issues

- Use branches such as `feature/`, `fix/`, `docs/`, and `chore/`. Never push to `main`.
- Write documentation, issues, PRs, and commit messages in English.
- Give a planned issue an ID prefix such as `[RUN-001]`, acceptance criteria, and dependencies.
- The label `needs:owner` marks an issue with a decision or action that only the owner can take. Do the other work in the issue, but stop at that step until the owner responds.

## Review and merge

1. Record in the PR the commands you ran, their results, what you did not verify, and the outcome of each review.
2. Wait for the Codex review on GitHub. Reply to every thread with the fix commit or the reason for declining.
3. After fixes, comment exactly `@codex review`. Confirm that the new review covers the latest commit. Repeat while it raises new findings.
4. Squash merge only when required CI passes, the independent review is done, Codex has reviewed the latest commit, and no Codex finding is open. A finding is open until its thread has a reply with the fix commit or the reason for declining. Use the PR title and description as the commit message, so keep them current.

The pull request itself defines what CI does. Read every change under `.github/`, and do not rely on a green check if there is one.

The owner approves every merge of a pull request that neither the owner nor an agent directed by the owner opened. That includes Dependabot. Merged code runs on the PC and the Mac without another question. The owner's approval is also needed for the steps in the [threat model](docs/threat-model.md#what-needs-the-owners-approval), for those named under [Security](#security), and for decisions marked `needs:owner`.

If a review cannot run because of a usage limit, a missing integration, or an error, record the reason in the PR and leave it open. A missing review is not a clean review, and a local review does not replace it.

When reviews keep raising the same point, add a rule to this file.
