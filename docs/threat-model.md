# Threat model

This page lists what XcodeLinuxCloud must protect, who could attack it, and which control answers each threat. [ADR-0004](adr/0004-trust-boundaries.md) sets the boundaries, and [ADR-0007](adr/0007-authentication-and-isolation.md) chooses the mechanisms.

The controls are requirements. A control exists only when the issue in the last column is closed. Do not run the coordinator or the runner for real work before the controls that concern them exist.

## What we protect

| Asset | Where it is | Why it matters |
| --- | --- | --- |
| Signing keys | Mac | Someone could sign software in the owner's name |
| Pairing record and tunnel identity | Linux PC | Gives developer access to the iPhone |
| The iPhone | USB port of the Linux PC | Runs the submitted code |
| Source code | Mac | Private |
| Signed apps, test settings, and test output | Mac, coordinator, runner | Contain team data, device identifiers of the profile, and possibly tokens |
| Credentials of clients and runners | Mac, Linux PC | Allow submitting or taking jobs |
| TLS key of the coordinator | Linux PC | Its owner can pose as the coordinator and collect tokens and apps |
| The home network | Around all of them | Holds unrelated private devices |

## Who could attack

| Actor | Can do from the start |
| --- | --- |
| Author of a public pull request | Send code to the public repository |
| Device on the home network | Connect to the coordinator, and read and change traffic |
| Client with a stolen or misused credential | Submit any job that the coordinator accepts |
| App or test under test | Run code on the iPhone, print anything, and reach what the iPhone can reach |
| Another user or program on the Linux PC | Open local sockets and loopback ports |
| Web page open in a browser on the Linux PC | Send requests to loopback ports |
| Hostile USB device | Talk to `usbmuxd` and go-ios |
| Compromised dependency | Run code in the coordinator, the runner, or the CLI |

A person with root access to the Linux PC or with access to the owner's Mac account is out of scope. They control everything this system uses. The owner's own account on the PC can become root, so the isolation protects only partly against programs that run in it.

## Threats and controls

| Threat | Control | Issue |
| --- | --- | --- |
| A public pull request runs on the PC or the iPhone | No self-hosted runner is registered for this repository. [CI](ci.md) uses only GitHub's machines. Pull requests never become jobs | [#4](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/4) |
| Somebody on the network submits a job, or reads or changes traffic | TLS 1.3 with a pinned certificate, and a token for each client | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| The coordinator is reachable from the internet | It refuses wildcard and globally routable addresses. The owner forwards no port to it | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| Somebody uses a pairing text that leaked | The secret works once and for 10 minutes. The owner accepts by typing the code that the Mac shows, and the Mac shows none if somebody else was first | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| Somebody copies the TLS key of the coordinator | Only the coordinator can read it. `xlc-service replace-certificate` replaces it and revokes all tokens. A Mac trusts the old key until its owner runs `xlc unpair` there | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| Somebody blocks the coordinator with connections or failed attempts | Limits in total and for each address. Failed attempts never block a correct token. Filling the connections for a while stays possible | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| Somebody guesses a token or a pairing code | 256 random bits, short validity of pairing codes, and a limit on failed attempts | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| A stolen token is used | The owner can list and revoke credentials. This also cancels the jobs of the client. A client token cannot take jobs, change settings, or pair others | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| A job runs a command on the PC | A job has only typed fields. The runner starts fixed programs with argument arrays | [#6](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/6), [#10](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/10) |
| Uploaded source code runs on the PC | Not supported. The SwiftPM backend works only for a local caller | [#10](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/10) |
| An artifact writes outside its directory | No archives. Strict paths, new directory, exclusive creation, no links | [#17](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/17), [#14](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/14) |
| A small file crashes a service or uses all its memory | Strict readers with limits on size, depth, and expansion. Limits on the memory of both services | [#17](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/17) |
| A client fills the disk | Limits during the upload, limits on logs and results, and a retention period | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18), [#14](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/14) |
| A file names one app to us and another to go-ios | Strict readers, and a comparison of the installed apps before the test starts | [#17](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/17), [#6](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/6) |
| A job overwrites or deletes the owner's app | It is refused if the app is already installed. Cleanup removes only the apps that the job was about to install. If the installation was interrupted or could not be checked, that can be a copy that the owner has installed since | [#6](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/6) |
| The app under test reads private data on the iPhone | A dedicated iPhone without private data or accounts | Owner |
| The app under test attacks the home network | Not prevented. Keep the iPhone in a guest network, or off Wi-Fi if it works without a connection. [Issue #5](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/5) checks this | Owner |
| A compromised coordinator, a local user, or a web page reaches the iPhone | Separate OS users, a private `usbmuxd` directory, a udev rule for the USB device, and a private network namespace | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18), [#6](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/6) |
| The coordinator or a local user copies the pairing record | `usbmuxd` keeps the records in a directory with a closed parent | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| A compromised coordinator attacks the home network or sends artifacts out | It can connect only to the addresses of the owner's clients, and has no sockets of system services | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| A compromised runner attacks the home network or sends data out | No network except loopback, and no sockets of system services | [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| A hostile USB device attacks `usbmuxd` or go-ios | Connect only the dedicated iPhone. `usbmuxd` gives up root before it opens a device. go-ios runs without root and without network | Owner, [#18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) |
| Logs reveal secrets | Known identifiers and credentials are removed. Test output is as private as the artifact | [#6](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/6), [#14](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/14) |
| Test output controls the developer's terminal | The CLI removes control characters | [#13](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/13) |
| A dependency or go-ios is replaced | Pinned versions, a waiting period, and a check of the go-ios digest at startup | [#4](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/4), [#6](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/6) |

## What remains

- A client with a valid token can run any app that the owner's certificate and iPhone accept. A token is as valuable as access to that iPhone.
- A compromised coordinator can read artifacts, forge results, choose which valid artifact runs, and attack the owner's clients over the network. It can also lie to the owner's commands, for example that all tokens are revoked. After a suspected compromise, remove everything with `sudo xlc-service uninstall --delete-data`, and install again. `replace-certificate` is not enough, because the jobs and artifacts stay. What was copied stays copied.
- A compromised runner controls the iPhone and can use the iPhone's network connection.
- The app under test can use the network connection of the iPhone.
- A flaw in `usbmuxd`, go-ios, or the kernel can defeat the isolation.

## What needs the owner's approval

An agent or contributor must ask the owner before each of these steps. An approval covers one step and does not extend to the next one.

| Step | Reason |
| --- | --- |
| Create, pair, or revoke a credential, or widen what a role may do | Decides who can use the iPhone |
| Create or replace the certificate or key of the coordinator | Every client depends on it |
| Install or change a system service, an OS user, a udev rule, the settings of `usbmuxd`, or its pairing records | Changes the PC for every program |
| Run any other command as root on the PC | Can undo every control on this page |
| Listen on a network address, or change a firewall or router | Exposes the PC |
| Install go-ios or change its version | Runs new code next to the iPhone |
| Pair an iPhone, mount a disk image, or turn on Developer Mode | Changes what the PC may do with the iPhone |
| Run the setup command with network access, or download a disk image | Leaves the isolation for that time |
| Erase the iPhone, or change its network, accounts, or passcode | The owner's device |
| Register the iPhone with Apple | Sends its identifier and uses one of the limited places |
| Use a signing certificate or profile outside the Mac | Exposes the owner's identity |
| Add a secret or a permission to GitHub Actions | Reaches beyond this repository |
| Run code from an outside pull request | See [AGENTS.md](../AGENTS.md#security) |
| Merge a pull request from outside or from Dependabot | The next build on the PC or the Mac runs its code |
| Register a self-hosted runner, or change the settings, rulesets, or Actions permissions of the repository | Decides whose code runs where |
| Spend money | Including paid runners |

## Decisions of the owner

- **2026-12-24:** Jobs run on a dedicated iPhone 15 Pro that is erased first and holds no private data or accounts.
