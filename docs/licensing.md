# Licensing of Apple software and tools

This page records what the license texts say about the ways this project could use Apple software, and what the owner decided. It is not legal advice, and its authors are not lawyers. Something can work technically and still not be allowed.

The texts were read on 2026-12-24. Statements about an agreement paraphrase it, so read the source before you rely on them. Inferences are marked. Statements about tools come from their source code or documentation, and nobody has tested them on a device, unless they link to a test.

## Summary

| Use | What the texts say | Project rule |
| --- | --- | --- |
| Build and sign tests on a Mac | Permitted | Supported |
| Keep a signed test bundle on Linux and install it from there | Not addressed by name. The DPLA's rule against hosting on a server covers the provisioning profile in it | Allowed by the owner, see [decision 1](#decisions-of-the-owner) |
| Test apps that other people wrote | Both agreements cover the developer's own apps. The DPLA prohibits signing a third party's app with your certificate | Allowed by the owner in part, see [decision 1](#decisions-of-the-owner) |
| Use Apple's developer disk image (DDI) on Linux | Not addressed by name. If it counts as Apple Software, this is prohibited | Allowed by the owner, see [decision 2](#decisions-of-the-owner) |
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

A test bundle can contain Apple files, such as the XCTest frameworks and the runner app for UI tests. It also contains a provisioning profile. The DPLA defines provisioning profiles as Apple Software (section 1). That the other files count as Apple Software is an inference.

Points against keeping a bundle on Linux:

- Apple Software may not be installed, used, or run on a computer that is not Apple-branded (Xcode 2.7).
- It may be copied only as a complete package or piece, and only for permitted uses (Xcode 2.5).
- It may not be uploaded to or hosted on a server, in whole or in part, without Apple's written permission (Xcode 2.7, DPLA 2.6). The coordinator is a server.
- Provisioning profiles may not be used in connection with devices that are not Apple-branded (DPLA 2.6).

Points for it:

- Xcode itself puts these files into the bundle, and section 2.2.B expects such bundles to be installed on test devices.
- Linux would not execute the files. This is an inference. Whether storing and sending them counts as use is unclear.

No text says which computer must install an app on a test device. The iOS license allows third-party software to use Apple's private interfaces only as far as Apple authorized it (2(a)). It also gives no right to use those interfaces for developing third-party software. go-ios talks to such interfaces. Whether the clause covers this use is unclear.

### Apps of other people

The Xcode agreement lets you install your own apps, for use by you and the developers you authorized (2.2.B). The DPLA's grants for test devices also cover your own apps (2.1). It prohibits signing a third party's app with your certificate (5.1(d)). A narrow exception lets a service provider sign a developer's app with its own development certificate, test it internally for that developer, and delete it within a reasonable time (5.1(f)).

So it matters who signs:

- **Your own certificate.** This is prohibited unless the exception applies.
- **The author's certificate.** The author's agreement limits who may test the app. Under the Xcode agreement, only the author's authorized developers may use it, and no third parties (2.2.B, 2.4). The DPLA limits testing to authorized test units and registered devices (2.1). Whether your iPhone qualifies depends on your relationship with the author.

### Developer disk image

XCTest needs the DDI on the iPhone. No text that we read mentions it. It comes with Xcode, so the rules for Apple Software probably apply. This is an inference. If they do, the Xcode agreement prohibits installing or using the DDI on Linux (2.7) and copying it for that purpose (2.5). Its opening notice also authorizes no download or use other than for running on an Apple-branded product with macOS.

For iOS 17 and later, the computer that mounts the DDI requests a ticket for that iPhone from Apple's server. With go-ios on Linux, the Linux PC would do that. The agreements allow access to Apple's services only through means that Apple provides and only for use on Apple-branded products (Xcode 2.9, DPLA 2.8), and not from another computer (Xcode 2.7). Whether this server counts as such a service is unclear.

| Way to mount the DDI | Apple files on Linux | Assessment |
| --- | --- | --- |
| Xcode on the Mac mounts it, then the iPhone moves to the Linux PC | None | Least exposed. Nobody has tested that the mount survives the move. An image that go-ios had mounted ([issue #5](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/5)) did not survive a [restart of the iPhone](installation.md#verified) |
| go-ios mounts a copy from the owner's own Xcode | DDI and ticket | Probably prohibited, if the DDI counts as Apple Software |
| go-ios or pymobiledevice3 downloads it from a mirror | DDI and ticket | No permission from Apple was found, and go-ios checks no checksum |

### Apple SDKs on Linux

This is the clearest case. The Xcode agreement authorizes use only on an Apple-branded product running macOS. It prohibits using the SDKs separately (2.5) and installing, using, or running Apple Software on another computer (2.7). The DPLA repeats this for the SDKs (2.6). There is no exception for personal use or for people who also own a Mac.

xtool extracts the SDK from an Xcode download. Its documentation asks the user to accept Apple's license, but does not discuss these clauses. It also logs in to Apple's developer services, with an API key or a password. The DPLA limits access to those services to the web portal and Apple-branded products (2.1). We did not check whether the terms of the API allow more.

### Redistribution

Neither agreement lets us redistribute Apple Software in whole or in part without Apple's written permission (Xcode 2.7, DPLA 2.6). We apply this to SDKs, DDIs and their tickets, XCTest files, built runner apps, and provisioning profiles. The agreements do not name all of these. Test fixtures in this repository must be synthetic.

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

**Caveat for go-ios.** A comment in [`rwcendpoint.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/ios/tunnel/rwcendpoint.go) of v1.3.2 says that the code comes from a GPL project, and that go-ios might have to use the GPL too. That project, tun2socks, changed from GPL-3.0 to MIT in April 2025, after go-ios had copied the code in July 2024. Clarify this before shipping go-ios.

## Decisions of the owner

The owner, @zunda-pixel, answered these questions on 2026-12-24. The questions did not mention every clause on this page:

- On signed bundles, the question said that the rules on servers and on provisioning profiles may prohibit the use.
- On the DDI, it said that copying it from Xcode to Linux may fall under the ban on other computers, and that no permission from Apple for third-party copies could be confirmed.
- On the SDK, it said that both agreements expressly prohibit the use.

The answers apply to the owner's own machines. They do not change what the texts say, and they are no permission from Apple. Anyone else who runs this software must decide for themselves.

1. **Signed test bundles may be stored on the Linux PC and installed from there.** The owner included apps that other people wrote. The question did not mention that the DPLA prohibits signing such an app with the owner's certificate, so this decision does not cover that. The security rules still apply: only authenticated clients can submit a job, public pull requests never become jobs, and running jobs for other people stays out of scope.
2. **A DDI may be used on Linux.** It may be a copy from the owner's Xcode or a download from a third party.
3. **Apple SDKs may be used on the Linux PC for the xtool experiment.** The question said that both agreements expressly prohibit this, and the owner decided to go ahead. The decision covers the SDK only. Logging in to Apple's developer services from Linux, or keeping signing keys there, needs another decision.

The owner did not decide to redistribute anything. This repository and its releases contain no Apple files, no DDI, and no link that downloads one automatically.

Because these decisions do not rest on a confirmed license, two rules follow:

- The MVP must work without an Apple SDK on Linux.
- Documentation for other users must name the clauses before it describes such a setup, and must not call it permitted.

## Open points

- We have not asked Apple about any of this.
- The owner has not decided whether to sign apps of other people.
- We have not inspected a real test bundle, so the list of Apple files in it comes from other projects.
- We did not consider local law, which may limit license terms.
