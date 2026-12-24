# ADR-0001: MVP scope and components

Status: Accepted, 2026-12-24

## Context

A developer has a Mac with Xcode, a Linux PC, and an iPhone. Tests on the physical iPhone occupy the Mac today. The Linux PC could run them instead, but Xcode does not run on Linux, and Apple's agreements prohibit using its SDKs there, see [Licensing](../licensing.md).

## Decision

### Scope

The MVP does one thing: it runs tests that a Mac already built and signed on an iPhone attached to a Linux PC.

1. The CLI on the Mac runs `xcodebuild build-for-testing` for a device destination and collects the products.
2. The CLI uploads the products to the coordinator and submits a job.
3. A runner with a matching iPhone takes the job, installs the products, and runs the tests through go-ios.
4. The CLI shows the logs and results, and exits with a code that matches the outcome.

These are not goals of the MVP:

- Running the iOS Simulator on Linux.
- Compiling or signing Apple platform apps on Linux. xtool stays an experiment, and nothing in the MVP may depend on it.
- Accepting every Xcode project, test plan, test type, or iOS version. Only combinations verified on a real device are supported.
- Producing an `.xcresult` bundle. go-ios does not create one.
- Running source code that a client uploads. The SwiftPM backend works only on a local checkout until isolation exists.
- Running jobs for other people, or for pull requests from the public.

### Components

| Component | Runs on | Responsibility |
| --- | --- | --- |
| CLI (`xlc`) | Mac or Linux | Submits, follows, and cancels jobs. Lists runners and devices |
| Xcode backend | Mac | Runs `xcodebuild` and describes the products in a manifest |
| Coordinator (`xlc-coordinator`) | Linux | Authenticates callers, stores artifacts and job state, and assigns jobs |
| Runner (`xlc-runner`) | Linux | Advertises capabilities, leases a device, runs one job per device, and reports the result |
| go-ios backend | Linux, inside the runner | Drives the iPhone |
| SwiftPM backend | Any host with Swift | Builds and tests a Swift package from a local checkout |
| xtool backend | Linux | Experimental. Off unless a job asks for it by name |
| Core | Everywhere | Shared types for jobs, capabilities, artifacts, and results |

```mermaid
flowchart LR
  subgraph M["Mac"]
    CLI[xlc] --> XB[Xcode backend]
  end
  subgraph L["Linux PC"]
    C[xlc-coordinator]
    R[xlc-runner] --> G[go-ios]
  end
  CLI -- "submit, upload, follow" --> C
  R -- "take job, report" --> C
  G -- USB --> P[iPhone]
```

The coordinator and the runner are separate processes under different OS users, even on one PC. The coordinator listens on the network but must not be able to reach the iPhone or its pairing records. The runner can reach them but opens no port on the network, because it connects to the coordinator. Separate processes alone do not enforce this on Linux, so [ADR-0004](0004-trust-boundaries.md) requires more. A runner on a second Linux PC is possible later, but it needs another decision about its connection, see [ADR-0007](0007-authentication-and-isolation.md).

### Module boundaries

All components live in this package, one target each.

- Core imports no networking, process, or backend module. Rules that two components must apply in the same way, such as the checks of a manifest or an `.xctestrun` file, live in Core.
- A backend depends on Core and never on another backend.
- The coordinator imports no backend. It knows jobs and capabilities, not tools.

## Alternatives

- **One Linux process for the coordinator and the runner.** Simpler to deploy, but it could not be isolated. A flaw in the network code would reach the device and its pairing records.
- **SSH from the Mac to the Linux PC, without a coordinator.** Enough for one user and one device. It has no queue, no exclusive device use across clients, and no record of a job after the connection drops. It also gives the client a shell on the runner.
- **Reuse [XcodeHomeCloud](https://github.com/lynns-lab/XcodeHomeCloud).** Its split between coordinator and runner informed this design. Its runners are Macs, so it does not cover Linux with a device.
- **A virtual iPhone through [vphone-cli](https://github.com/Lakr233/vphone-cli).** Its README requires an Apple Silicon Mac, so it cannot run on the Linux PC.

## Consequences

- The Mac still builds. The MVP frees it from running tests, not from compiling them.
- The MVP depends on go-ios supporting the iPhone's iOS version. [Issue #5](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/5) must confirm that before the backend is built.
- It also depends on Apple's developer disk image, which must be mounted on the iPhone. [Licensing](../licensing.md) records which sources the owner allows.
- Two Linux services need setup and updates instead of one. [Issue #18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) covers the coordinator, and [issue #19](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/19) the Xcode backend.
