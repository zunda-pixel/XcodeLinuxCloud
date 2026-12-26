# Architecture decision records

An ADR records one decision, its reasons, and its cost. Write one before you add a dependency or change a component boundary, the job lifecycle, the artifact format, or a trust boundary.

| ADR | Decision |
| --- | --- |
| [0001](0001-mvp-architecture.md) | MVP scope, components, and where they run |
| [0002](0002-job-lifecycle.md) | Job states, capabilities, device leases, and failure handling |
| [0003](0003-artifact-contract.md) | How test products travel from the Mac to the runner |
| [0004](0004-trust-boundaries.md) | Who trusts whom, and what each host may hold |
| [0005](0005-go-ios-adapter.md) | go-ios as a child process, and how to read its results |
| [0006](0006-dependencies.md) | Swift packages and how they are chosen |
| [0007](0007-authentication-and-isolation.md) | How callers prove who they are, and what keeps others away from the iPhone |
| [0008](0008-coordinator-storage.md) | How the coordinator keeps jobs and artifacts on disk |
| [0009](0009-runner-protocol.md) | How a runner gets its jobs and reports on them |

## Rules

- Copy the headings of an existing ADR: Status, Context, Decision, Alternatives, Consequences.
- Merging the PR accepts the ADR.
- To reverse a decision, write a new ADR and mark the old one as superseded. Fix errors and add verified facts in place.
- Separate what someone ran from what they only read. Name the version in both cases.
