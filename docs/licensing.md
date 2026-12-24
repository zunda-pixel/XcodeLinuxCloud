# Licensing of Apple software and tools

This page records what the license texts say about the ways this project could use Apple software, and what the owner decided. It is not legal advice, and its authors are not lawyers. Something can work technically and still not be allowed.

The texts were read on 2026-12-24. An inference is marked as such. Everything else is a paraphrase of the text, so read the source before you rely on it.

## Summary

| Use | What the texts say | Project rule |
| --- | --- | --- |
| Build and sign tests on a Mac | Permitted | Supported |
| Keep a signed test bundle on Linux and install it from there | Not addressed by name. Some clauses point against it | Allowed by the owner, see [decision 1](#decisions-of-the-owner) |
| Use Apple's developer disk image (DDI) on Linux | Not addressed by name. General clauses probably reach it | Allowed by the owner, see [decision 2](#decisions-of-the-owner) |
| Get a DDI from a third-party mirror | Redistribution needs Apple's written permission. None was found | Allowed by the owner, see [decision 2](#decisions-of-the-owner) |
| Use an Apple SDK on Linux, for example with xtool | Prohibited by both agreements | Allowed by the owner despite the text, see [decision 3](#decisions-of-the-owner) |
| Ship Apple files in this repository or its releases | Prohibited without Apple's written permission | Never |

## Sources

| Text | Version |
| --- | --- |
| [Xcode and Apple SDKs Agreement](https://www.apple.com/legal/sla/docs/xcode.pdf) | EA2002, dated 06/08/2026 |
| [Apple Developer Program License Agreement](https://developer.apple.com/support/downloads/terms/apple-developer-program/Apple-Developer-Program-License-Agreement-English.pdf) (DPLA) | LYL262, October 29, 2026 |
| [macOS 27 license](https://www.apple.com/legal/sla/docs/macOS27.pdf) | EA2005, dated 07/11/2026 |
| [iOS and iPadOS 27 license](https://www.apple.com/legal/sla/docs/iOS27_iPadOS27.pdf) | EA2006, dated 7/11/2026 |

The version that binds a developer is the one accepted in their own account. It may differ from these.

## What the texts say

### Building and signing on a Mac

The Xcode agreement lets a developer install Xcode on Apple-branded computers and use the iOS SDK to develop and test apps (section 2.2.A). It also lets them install their own apps on a limited number of their own test devices with provisioning profiles (2.2.B). The DPLA has similar grants for registered devices (2.1) and allows signing for testing (5.1).

### Signed test bundles on Linux

A test bundle can contain Apple files, such as the XCTest frameworks and the runner app for UI tests. It also contains a provisioning profile. That these files count as Apple Software under the agreements is an inference.

Points against keeping a bundle on Linux:

- Apple Software may be copied only as a whole (Xcode 2.5).
- It may not be uploaded to or hosted on a server, in whole or in part, without Apple's permission (Xcode 2.7, DPLA 2.6). The coordinator is a server.
- Provisioning profiles may not be used in connection with devices that are not Apple-branded (DPLA 2.6).

Points for it:

- Xcode itself puts these files into the bundle, and section 2.2.B expects such bundles to be installed on test devices.
- Linux would store and send the files, but not execute them. This is an inference.

No text says which computer must install an app on a test device. The iOS license allows third-party software to use Apple's private interfaces only as far as Apple authorized it (2(a)). go-ios talks to such interfaces. Whether the clause covers this use is unclear.

### Developer disk image

XCTest needs the DDI on the iPhone. No text that we read mentions it. It comes with Xcode, so the rules for Apple Software probably apply. This is an inference.

For iOS 17 and later, the computer that mounts the DDI requests a ticket for that iPhone from Apple's server. With go-ios on Linux, the Linux PC would do that. The Xcode agreement allows access to Apple's services only through means that Apple provides (2.9). Whether this server counts is unclear.

| Way to mount the DDI | Apple files on Linux | Assessment |
| --- | --- | --- |
| Xcode on the Mac mounts it, then the iPhone moves to the Linux PC | None | Least exposed. Nobody has tested that the mount survives the move. A restart of the iPhone removes it |
| go-ios mounts a copy from the owner's own Xcode | DDI and ticket | Unclear, see above |
| go-ios or pymobiledevice3 downloads it from a mirror | DDI and ticket | No permission from Apple was found, and go-ios checks no checksum |

### Apple SDKs on Linux

This is the clearest case. The Xcode agreement authorizes use only on an Apple-branded product running macOS. It prohibits using the SDKs separately (2.5) and installing or running Apple Software on another computer (2.7). The DPLA repeats this for the SDKs (2.6). There is no exception for personal use or for people who also own a Mac.

xtool extracts the SDK from an Xcode download. Its documentation asks the user to accept Apple's license, but does not discuss these clauses.

### Redistribution

Neither agreement lets us redistribute Apple Software in whole or in part. That covers SDKs, DDIs and their tickets, XCTest files, built runner apps, and provisioning profiles. Test fixtures in this repository must be synthetic.

### Virtual machines

The macOS license allows virtual machines only on Apple-branded computers (2.B(iii), 2.J). This project does not plan to run macOS on Linux.

## Tools

We start these tools as separate programs that the owner installs, and we distribute none of them. The duties in the last column would apply if that changed.

| Tool | License | If we shipped it |
| --- | --- | --- |
| [go-ios](https://github.com/danielpaulus/go-ios) | MIT, with a caveat below | Include its notice and those of its dependencies |
| [xtool](https://github.com/xtool-org/xtool) | MIT | Include its notice and those of its dependencies |
| [usbmuxd](https://github.com/libimobiledevice/usbmuxd) | GPL-2.0 or GPL-3.0 | Provide the license and the complete source |
| [libimobiledevice](https://github.com/libimobiledevice/libimobiledevice) | LGPL-2.1 or later | Provide the license and the library's source, and allow relinking |
| [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) | GPL-3.0 or later | Provide the license and the complete source |

**Caveat for go-ios.** A comment in [`rwcendpoint.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/ios/tunnel/rwcendpoint.go) of v1.3.2 says that the code comes from a GPL project, and that go-ios might have to use the GPL too. Clarify this before shipping go-ios.

## Decisions of the owner

The owner, @zunda-pixel, made these decisions on 2026-12-24 after reading a summary of the clauses above. They record which risk the owner accepts for their own machines. They do not change what the texts say, and they are no permission from Apple. Anyone else who runs this software must decide for themselves.

1. **Signed test bundles may be stored on the Linux PC and installed from there.** This includes apps that other people wrote. The security rules still apply: only authenticated clients can submit a job, and public pull requests never become jobs.
2. **A DDI may be used on Linux.** It may be a copy from the owner's Xcode or a download from a third party.
3. **Apple SDKs may be used on the Linux PC for the xtool experiment.** The agreements prohibit this use in plain words. The owner knows that and accepts the risk.

The owner did not decide to redistribute anything. This repository and its releases contain no Apple files, no DDI, and no link that downloads one automatically.

Because these decisions rest on accepted risk and not on a confirmed license, two rules follow:

- The MVP must work without an Apple SDK on Linux.
- Documentation for other users must name the clauses before it describes such a setup, and must not call it permitted.

## Open points

- We have not asked Apple about any of this.
- We have not inspected a real test bundle, so the list of Apple files in it comes from other projects.
- We did not consider local law, which may limit license terms.
