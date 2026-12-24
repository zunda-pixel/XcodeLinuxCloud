# ADR-0004: Trust boundaries

Status: Accepted, 2026-12-24

## Context

The system runs programs on a home PC and on an iPhone, inside a home network. This ADR sets the boundaries that every component must respect. [Issue #3](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/3) adds the threat model and chooses the mechanisms, such as how callers authenticate and how the services are isolated.

On Linux, `usbmuxd` manages the USB connection to the iPhone and stores its pairing record. The source of [usbmuxd 1.1.1](https://github.com/libimobiledevice/usbmuxd/blob/1.1.1/src/main.c#L113), the version that Ubuntu 26.04 packages, makes its socket writable for every local user. It returns the pairing record to any caller. A process that can reach the socket can therefore reach the iPhone, whoever owns the process. Nobody has tested this with a device yet.

## Decision

### What each part may hold

| Part | Holds | Must never have |
| --- | --- | --- |
| Mac | Signing keys, source code, its own client credential | Pairing records of the runner |
| Coordinator | Artifacts, job state, and the data to verify credentials | Signing keys, pairing records, or access to USB, the `usbmuxd` socket, or the tunnel agent |
| Runner | Its own credential, the tunnel identity, artifacts of its current jobs | Signing keys, client credentials |
| `usbmuxd` | Pairing records | Callers other than the runner |
| iPhone | The installed test apps | Anything private |

### Boundaries

1. **Client to coordinator.** Every request is authenticated and encrypted. An unauthenticated caller learns nothing beyond the fact that a service exists. The coordinator checks what the caller may do, not only who it is.
2. **Runner to coordinator.** The runner authenticates the coordinator, and the other way round. A runner credential cannot submit jobs, and a client credential cannot take them.
3. **Coordinator to runner.** The runner validates each job and artifact again. A job names a job kind and typed parameters. It cannot carry a command line, a shell script, or a path outside its artifact.
4. **Local processes to the iPhone.** The coordinator and the runner run as different OS users. Only the runner and its go-ios processes may reach the `usbmuxd` socket and the tunnel agent. Separate users alone do not achieve this, because neither the socket nor the agent checks its callers, and a loopback address is open to every local user. Issue #3 must choose a control that does, such as a private network namespace and stricter socket permissions.
5. **Test code to everything else.** Tests run on the iPhone, not on the PC. The app under test is still code from a client. It can use the iPhone's data and reach the home network, including the coordinator.
6. **Network.** The coordinator listens only on an address that the owner configured. It refuses to start on a wildcard or globally routable address, including an IPv4 address mapped to IPv6. It is reachable from a private network only, never from the internet.

No service listens on the network until issue #3 has chosen the mechanisms for boundaries 1, 2, and 4, and they are in place.

### The iPhone

Use an iPhone that holds nothing private. Running jobs on a personal iPhone is a risk that the owner must accept explicitly, and issue #3 records that choice.

### Untrusted code

Public pull requests never become jobs. CI for this repository runs on GitHub-hosted runners without access to the home network or a device.

A SwiftPM build runs the package's own code, in macros, plugins, and tests. For that reason the runner does not accept uploaded source until an ADR defines its isolation.

### Logs

The runner removes the credentials, UDIDs, serial numbers, device names, and pairing data that it knows before a log leaves it. It cannot recognize a secret that a test prints. Test output is therefore as sensitive as the artifact and has the same lifetime and readers. The raw output of go-ios contains device identifiers and stays on the runner.

## Alternatives

- **Trust everything on the home network.** Any compromised device at home could then run code on the iPhone and read signed apps.
- **Let the coordinator validate artifacts for the runner.** Less work, but one flaw in the network-facing service would then write files on the host that controls the device.

## Consequences

- Setup needs separate OS users, a change to the default access of `usbmuxd`, and a step that pairs each client and runner with the coordinator.
- These boundaries limit the damage of a compromise but do not remove it:
  - A compromised coordinator can read every artifact, forge results, and choose which valid artifact runs on the iPhone.
  - A compromised runner controls the iPhone and can advertise false capabilities to attract jobs.
  - A malicious client can make its own test results say anything. A result is no proof against its author.
- Issue #3 must also cover other local users of the PC, web pages open in a browser on it, and hostile USB devices.
