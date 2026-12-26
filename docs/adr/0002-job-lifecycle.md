# ADR-0002: Job lifecycle, capabilities, and failures

Status: Accepted, 2026-12-24

## Context

A test run can fail because a test failed, or because a cable came loose. A developer reacts differently to each. An iPhone also runs one test session at a time, and a second run started by mistake can disturb the first.

## Decision

### States

| State | Meaning | Next |
| --- | --- | --- |
| `queued` | Accepted. All artifacts are present | `assigned`, `finished` |
| `assigned` | A runner took the job and is preparing. Nothing has started on the device | `running`, `queued`, `finished` |
| `running` | The runner may change the device | `finished` |
| `finished` | Terminal. Has exactly one outcome, which never changes | None |

A runner changes the device only after the coordinator has recorded `running` and confirmed it. Installing an app counts as changing the device. If no answer arrives, the runner asks again, and the coordinator gives the same answer for the same attempt, unless a cancellation has been stored since. If the coordinator refuses, the runner drops the job.

### Outcomes

| Outcome | Meaning |
| --- | --- |
| `passed` | The job did all it was asked to do. For tests, at least one test ran, and none failed |
| `testsFailed` | The run completed, and at least one test failed. Or a test ended the run with a crash |
| `buildFailed` | A build job could not compile its package |
| `infrastructureError` | The result cannot be trusted, for example after a disconnect, a crash of the runner, or unreadable output |
| `timedOut` | A time limit ended the job |
| `cancelled` | The user ended the job |

Anything unclear is an `infrastructureError`, never `passed`. A test run without tests is unclear.

The first cause decides the outcome: the end of the run, a time limit, or a cancellation. The runner reports it as soon as it is known, and cleans up without waiting for the answer. The coordinator stores it. A stored outcome wins over everything that happens later. Cleanup affects only whether the device becomes available again. The job is `finished` when cleanup ends or reaches its own time limit.

Logs, and any results collected so far, are kept and shown for every outcome. After a timeout or a cancellation, structured results may be missing, because go-ios prints them only at the end of a run.

### Exit codes of the CLI

| Code | Meaning |
| --- | --- |
| 0 | `passed` |
| 1 | `testsFailed`, and nothing else |
| 64 | Wrong command-line usage |
| 65 | `buildFailed`, or `xcodebuild` failed on the Mac before a job existed |
| 69 | `infrastructureError`, a failed upload, or a coordinator that cannot be reached or cannot answer at the moment |
| 70 | Any other error in the CLI, such as a machine that is not paired, a request that the coordinator refuses, or output that cannot be written |
| 124 | `timedOut` |
| 130 | `cancelled` |

Swift Argument Parser exits with 1 for an ordinary Swift error. The CLI must catch every error and choose a code, or a network problem would look like a failed test.

### Capabilities

A runner advertises facts as typed keys and values, such as the OS, architecture, tool versions, and each device's model, iOS version, and availability. A job lists what it needs. A requirement is an exact value or a minimum version.

- The coordinator assigns a job only if every requirement matches. All device requirements must match the same device.
- A capability is something the runner checked, not something it assumes. A missing value never matches.
- Experimental capabilities have an `experimental.` prefix. They match only if the job names them, so an ordinary job never lands on xtool.
- A device appears under a random ID that the runner creates. The runner never reports the UDID, serial number, or device name. A development profile inside an artifact can still contain UDIDs, see [ADR-0003](0003-artifact-contract.md).

### Leases and attempts

- The runner leases a device to one job. It first checks that none of the job's apps is already installed, see [ADR-0005](0005-go-ios-adapter.md). Only then does it write their bundle identifiers to disk, and only after that does it install anything. A job refused by the check removes nothing and ends as `infrastructureError` with the reason. The runner deletes the record when it releases the lease, which it does only after it has confirmed that no process or app of the job is left on the device.
- If it cannot confirm that, it marks the device unavailable and gives the reason. The device returns only after a health check passes.
- Each assignment has an increasing attempt number. The coordinator accepts a report only for the current attempt, and only from the runner that holds it. No other runner may download the artifact of that attempt.

### Time limits

Waiting in the queue, preparing, running, and cleaning up have separate limits. The owner sets the maximum. A job can ask for less, except for cleaning up, which protects the device. The coordinator enforces the limit for the queue, and the runner enforces the others. If a runner exceeds them by a margin and no outcome is stored, the coordinator ends the job as `infrastructureError`, or as `cancelled` if a cancellation is stored. When a job is submitted and no connected runner matches it, the CLI says so at once.

### Cancellation

The coordinator stores a cancellation before it answers the user. A `queued` job finishes at once. For an `assigned` or `running` job, the runner stops the work and cleans up first. Pressing Ctrl-C in `xlc submit --wait` cancels the job. In `xlc wait`, it ends only the waiting, because somebody else may have submitted the job.

### Lost runners

A runner that misses its heartbeats is lost. If an outcome is already stored, the job finishes with it. Otherwise this table applies:

| State of its job | No cancellation stored | Cancellation stored |
| --- | --- | --- |
| `assigned` | Back to `queued`. After a fixed number of times, `infrastructureError` | `cancelled` |
| `running` | `infrastructureError` | `cancelled` |

- A `running` job is never retried automatically, because the first run may still be active on the device. The user decides whether to submit it again.
- The limit on requeuing stops an artifact that crashes runners from taking down one after another.
- A runner that cannot reach the coordinator continues the job it is running. It enforces the time limits itself, so the run always ends. When it reconnects, it first asks for the state of the job. If the job is `finished` or cancelled, or if the coordinator rejects its credential or the attempt, it stops at once and cleans up.
- A job that is `finished` because its runner was lost may still be running on the device. The CLI says so.
- The runner sends a late report only after it has cleaned up. The coordinator accepts one for a `finished` job, and treats an identical one sent again as the same report. It marks the report as late, never replaces earlier data, and refuses it after the data of the job has expired. The report does not change the outcome.

### Restarts

- **Coordinator.** Jobs, attempts, cancellations, and outcomes are on disk before the coordinator confirms them to anyone. After a restart, runners get a grace period to reconnect before they count as lost.
- **Runner.** It starts with every device unavailable. It does not look for processes of an earlier session. They all ended with it if the runner was started as documented: in a process namespace of its own, or in a unit of systemd that ends every process. A process ID could be reused, so it would prove nothing. It removes only the apps in its stored lease, and makes the device available after a health check. It reports a new session, and the coordinator treats every job of the earlier session like the job of a lost runner. A crash right after a restart therefore counts toward the limit on requeuing.

## Alternatives

- **A single `failed` outcome.** Simpler, but a loose cable would look like a broken app.
- **Automatic retry of every lost job.** More convenient, but it can run two sessions on one device.
- **Stop a run as soon as the coordinator is unreachable.** It frees the device sooner, but a short restart of the coordinator would end healthy runs.

## Consequences

- A script can tell a broken test from a broken setup by exit code alone.
- A runner lost during a run costs a manual resubmission.
- [Issue #17](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/17) implements these types, [issue #18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) persistence, and [issue #12](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/12) the queue and leases. The values of the limits are chosen there.
