# Installing the services on the Linux PC

This page is for the owner of the PC. [`xlc-service`](../services/xlc-service) installs the coordinator, the runner, and the [isolation](adr/0007-authentication-and-isolation.md#isolation-on-the-pc) that they need. It needs root, so only the owner runs it. Read it and the files next to it first.

> [!WARNING]
> Nobody has installed this on a PC with an iPhone yet. What was tried is [below](#verified).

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

The same command updates everything. It keeps the certificate, the tokens, and the jobs. A running job ends. The command fails if the coordinator or the runner does not keep running.

## Prepare the iPhone

Unlock the iPhone and connect it. Then:

```sh
sudo xlc-service iphone
sudo xlc-service iphone pair
sudo xlc-service iphone mount --image PATH/TO/Restore --root-certificate PATH/TO/AppleIncRootCertificate.cer
```

The first command shows what is missing. `pair` waits until you accept on the iPhone. `mount` is needed again whenever the iPhone has restarted. The directory of the image contains `BuildManifest.plist`.

The runner pauses during these commands. They refuse to start while a job runs. A job that starts in the same moment ends.

`mount` asks a server of Apple for a signature. For that time, go-ios has a network. It can connect to `gs.apple.com` over IPv4, but to no other address, neither on this PC nor in the home network. Only programs of this PC that offer an [abstract socket](adr/0007-authentication-and-isolation.md#consequences), such as the X server, stay in reach. It cannot see the data of the runner. It can use `usbmuxd`, which also hands out the pairing record of the iPhone.

The iPhone must stay unlocked for jobs.

## Use

| Task | Command |
| --- | --- |
| Pair a Mac | `sudo xlc-service pair`, and `xlc pair` on the Mac |
| Change the address of the PC or the clients | `sudo xlc-service network --address ADDRESS --client ADDRESS`. Name all clients |
| List or revoke tokens | `sudo -u xlc-coordinator xlc-coordinator tokens` |
| Give the runner a new token, for example after `tokens revoke-all` | `sudo xlc-service runner-token` |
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

**Not verified:**

- With an iPhone: the check when it is plugged in, `xlc-service iphone`, and a job in this isolation. On 2026-12-28, the owner's PC had the services installed and the rule closed the USB device to others, but `usbmuxd` could not reach its own socket and hid the iPhone. That is fixed, but not tried again yet.
- A restart of the PC.
- A client on another machine. The test connects from two addresses of the same machine.
