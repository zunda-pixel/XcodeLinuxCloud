# Installing the services on the Linux PC

This page is for the owner of the PC. [`xlc-service`](../services/xlc-service) installs the coordinator, the runner, and the [isolation](adr/0007-authentication-and-isolation.md#isolation-on-the-pc) that they need. It needs root, so only the owner runs it. Read it and the files next to it first.

> [!WARNING]
> This is new. One PC with one iPhone has used it for a few hours. What was tried is [below](#verified).

## What changes on the PC

- **Only the runner can use the iPhone.** Other programs no longer find it, such as `ios`, `idevice_id`, and the file manager.
- `usbmuxd` keeps its program and its settings, also if you have replaced them with a [drop-in file](https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html) of your own. It gets private directories for its socket and the pairing records. The existing records move there, so the iPhone stays paired.
- The PC listens on one private address. Only the machines that you name can connect.
- Two users without a login (`xlc-coordinator` and `xlc-runner`), two groups (`usbmux` joins one of them), three services, a timer, and a rule for the USB device of the iPhone are added.

## Before you start

- Ubuntu 26.04 on x86_64 with the package `usbmuxd`.
- go-ios 1.3.2 for Linux. The runner accepts no other build.
- A fixed address for the PC and for each client in the home network, for example through the settings of the router. Forward no port of the router to the PC.
- An iPhone with Developer Mode turned on.
- Apple's developer disk image, for example a copy from your own Xcode, and "Apple Inc. Root Certificate" from [Apple](https://www.apple.com/certificateauthority/). Read [Licensing](licensing.md) first. The image probably counts as Apple Software. The Xcode agreement then prohibits installing or using it on Linux (2.7) and copying it for that purpose (2.5). The agreements also limit how a computer may use Apple's services (Xcode 2.7 and 2.9, DPLA 2.8). It is unclear whether the server that signs the image is one of them.

## Install or update

Build as your own user. The option puts the Swift runtime into the programs.

```sh
swift build -c release --static-swift-stdlib
```

Then install, with the address of this PC and one `--client` for each machine that may connect:

```sh
sudo services/xlc-service install --programs "$(swift build -c release --static-swift-stdlib --show-bin-path)" --go-ios PATH/TO/ios --address 192.168.1.10 --client 192.168.1.20
```

Then unplug the iPhone and connect it again. A program that had opened it before could otherwise keep it.

Until now, every user of this PC could read the pairing records of the iPhone. The installation moves them, but a copy that somebody made before stays valid. If that is possible, pair the iPhone again.

The same command updates everything. It keeps the certificate, the tokens, and the jobs. A running job ends. The command fails if the coordinator or the runner does not keep running. Run it also after you have removed the package `usbmuxd` with `apt purge` and installed it again.

## Prepare the iPhone

Unlock the iPhone and connect it. Then:

```sh
sudo xlc-service iphone
sudo xlc-service iphone pair
sudo xlc-service iphone mount --image PATH/TO/Restore --root-certificate PATH/TO/AppleIncRootCertificate.cer
```

The first command shows what is missing. `pair` waits until you accept on the iPhone. `mount` is needed again whenever the iPhone has restarted. The directory of the image contains `BuildManifest.plist`. Every user must be able to read the image and the certificate (`chmod -R a+rX`), because `mount` runs as `xlc-runner`. The directories above them can stay closed.

If the iPhone does not answer after it has restarted, although it is unlocked, run `sudo systemctl restart usbmuxd`. On 2026-12-30, this was necessary, see [issue #79](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/79).

The runner pauses during these commands. They refuse to start while a job runs. A job that starts in the same moment ends.

`mount` asks a server of Apple for a signature. For that time, go-ios has a network. It can connect to `gs.apple.com` over IPv4, but to no other address, neither on this PC nor in the home network. Only programs of this PC that offer an [abstract socket](adr/0007-authentication-and-isolation.md#consequences), such as the X server, stay in reach. It cannot see the data of the runner. It can use `usbmuxd`, which also hands out the pairing record of the iPhone.

The iPhone must stay unlocked for jobs.

For UI tests, turn on "Enable UI Automation" on the iPhone under Settings > Developer. Then send a job with one UI test while you look at the iPhone. It can ask for its passcode, and the job fails if nobody enters it within a minute. It is unknown how long the iPhone remembers this.

An app under test can show a page that looks like the request for the passcode. Enter it only for a job whose tests you trust, and use a passcode that you use nowhere else.

## Use

| Task | Command |
| --- | --- |
| Pair a Mac | `sudo xlc-service pair`, and `xlc pair` on the Mac |
| Change the address of the PC or the clients | `sudo xlc-service network --address ADDRESS --client ADDRESS`. Name all clients |
| List or revoke tokens | `sudo -u xlc-coordinator xlc-coordinator tokens`. Revoking a token also cancels the jobs of its client |
| Give the runner a new token, for example after `tokens revoke-all` | `sudo xlc-service runner-token` |
| Replace the certificate before it expires, or after somebody may have copied its key | `sudo xlc-service replace-certificate --end-all-pairings`. Then run `xlc unpair` on every Mac at once. Until then, whoever has the old key can still pose as the PC to it. Then pair it again. If the command says that the replacement is not finished, the coordinator stays off, also after a restart of the PC, until you repeat it |
| See when the certificate expires | From 60 days before, the coordinator writes a warning to the journal every day |
| See what happened | `journalctl -u 'xlc-*' -u usbmuxd` |
| Stop taking jobs | `sudo systemctl stop xlc-runner` |

## The check

Every minute, when an iPhone is plugged in, and before the runner starts, `xlc-check.service` looks from outside whether others could reach the iPhone. If so, it writes the reason to the journal and stops the runner. If `usbmuxd` itself is open to others, it stops that too, which also ends their connections. If a check takes longer than 30 seconds, it stops both. The runner does not come back by itself. Repair the cause, or run the installation again, and then:

```sh
sudo systemctl start usbmuxd xlc-runner
```

## Remove

```sh
sudo xlc-service uninstall --delete-data
```

This deletes the certificate, all tokens, and all jobs with their results, and ends all pairings with clients. The pairing records of the iPhone go back to `/var/lib/lockdown`, and `usbmuxd` works as before. The records stay readable only by `usbmuxd`, while Ubuntu makes new ones readable by everyone.

## Verified

[`services/test-installation`](../services/test-installation) installs everything for real, tries what each user and service can reach, pairs a client, makes each mistake that the check knows, stops both services right after their start, updates, and removes everything. It compares the PC before and after. Run it only on a machine that you throw away. [CI](ci.md) runs it on such a machine for every change.

On 2026-12-29, the owner's PC (Ubuntu 26.04.1, systemd 259, the owner's build 1.1.1-93-g3dccd2e of `usbmuxd`) ran the installed services with an iPhone 15 Pro (iOS 18.5) and a Mac (macOS 27.4) in the home network:

| Tried | Result |
| --- | --- |
| `xlc-service install` as an update, twice | The pairing of the iPhone and of the Mac stayed. The runner found the iPhone within two seconds |
| `xlc-service iphone` | Showed the iPhone as paired and unlocked, with the disk image mounted. The runner continued |
| `xlc-service pair` and `xlc pair` | The Mac was paired |
| Unit tests with XCTest and with Swift Testing | The right results after 7 to 9 s |
| The USB device of the iPhone, with `stat` | `600 usbmux:root`: only the user `usbmux` can open it. See the exception below, which is fixed |
| A connection to port 7443 from the PC itself, which is not a client | No answer |
| Ctrl-C during a test of 60 s | The job was cancelled after 3 s, and the next job worked |
| UI tests | Two runs failed after a minute. In the second one, the owner saw that the iPhone asked for its passcode. After that, two runs in a row gave the right results after 24 s, and one after the restart of the PC below. On the next day, the iPhone asked again. The owner entered the passcode, and the tests started after 16 s |
| A restart of the PC, with the iPhone connected and unlocked | The iPhone was available after 20 s, a minute before the owner logged in. No pairing was lost, and unit and UI tests ran |
| A restart of the iPhone, on 2026-12-30 | No pairing was lost. The iPhone did not answer until `usbmuxd` was restarted, see [issue #79](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/79). The disk image was no longer mounted, and `mount` hung because of [issue #80](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/80). After the correction, jobs worked, see below |

The first job failed because of the static build ([issue #71](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/71)). That is fixed.

Also on 2026-12-29, an update left the USB device of the iPhone open to the desktop user for 6 s, and the check stopped the runner ([issue #76](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/76)). On 2026-12-30, with the corrected rule, the iPhone was unplugged and plugged in again. Its new device node had no entry for the desktop user, which the old rule had left behind. A program of that user checked about every 4 ms whether it could open the device, from before the update until after that. The answer was always no.

After that update, the Mac sent one job each with XCTest, Swift Testing, and UI tests, under the limits on memory. All gave the right results. The runner with go-ios used at most 95 MiB of its 4 GiB, and the coordinator 17 MiB of its 1 GiB. The test apps were small.

On 2027-01-02, the trial with the restarted iPhone continued, with programs built from a6dadc0. `xlc-service iphone mount` mounted the disk image within 4 s, and the runner then reported the iPhone as available. The Mac, which had not been paired again, sent one job with XCTest and one with UI tests. Both gave the right results, after 12 s and 26 s. Before the UI tests, the iPhone asked for its passcode, and the tests started after 2 s.

**Not verified:**

- That a machine in the home network that is not on the list cannot connect. The test above covers it with two addresses of one machine.
- That the check runs when the iPhone is plugged in.
- `xlc-service iphone pair` with an iPhone. It was paired from before.
- With an iPhone, the other mistakes that the check must notice. Without one, the test above covers them.
- Whether `usbmuxd` needs a restart after every restart of the iPhone. That was tried once.
- A restart of the PC while the iPhone is locked.
- `xlc-service replace-certificate` with a Mac.
- The memory that go-ios needs to install a large app on an iPhone, and what happens when a job there reaches the limit.
- Several days of jobs without a break. From 2026-12-30 to 2027-01-02, the services ran for 70 hours, but without a job, because the disk image was not mounted. In that time, `usbmuxd` refused one connection, as it does after every 65,535 connections, see [issue #85](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/85). Whether that can fail a job is unknown.
- The `usbmuxd` of Ubuntu with an iPhone in this isolation.
