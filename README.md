# XcodeLinuxCloud

A self-hosted system that offloads builds and tests for Apple platform apps to your own Linux PC and physical iPhone.

> [!IMPORTANT]
> This project is not ready for use. Tests that Xcode built on a Mac run on an iPhone through a Linux PC with the [installed services](docs/installation.md), but this was tried only for a few hours, with one Mac, one PC, and one iPhone. Use it only in a private home network, and never make it reachable from the internet.

## Planned MVP

1. A Mac runs `xcodebuild build-for-testing` and signs the products. Signing keys stay on the Mac.
2. The Mac sends the signed products to an Ubuntu runner over an authenticated connection on a private network.
3. The runner uses [go-ios](https://github.com/danielpaulus/go-ios) to install the products on a physical iPhone with iOS 18 or later and run the tests.
4. The results and logs return to the Mac.

On 2026-12-27, and on 2026-12-29 with the installed services, all four steps worked in a home network, with a Mac (macOS 27.4), a PC (Ubuntu 26.04.1), and an iPhone 15 Pro (iOS 18.5). `xlc submit --wait` on the Mac sent the unit tests and then the UI tests of a sample and showed the right results, and Ctrl-C cancelled a job. Not everything is there yet:

- Build with `xcodebuild` yourself. The `.xctestrun` file must contain exactly one test target.
- Unit tests can use XCTest and [Swift Testing](docs/adr/0005-go-ios-adapter.md#swift-testing). With Swift Testing, the test plan must not select or skip tests or pass arguments to the app, and UI tests have to use XCTest.
- The iPhone must stay unlocked, with Apple's developer disk image mounted. Read [Licensing](docs/licensing.md) before you mount one.
- The runner accepts only go-ios 1.3.2 for Linux on x86_64.
- Before UI tests, the iPhone can ask for its passcode. Somebody has to enter it within a minute ([issue #44](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/44)).
- The [installation](docs/installation.md) of the services on the PC is new. Nobody has used them for several days yet ([issue #18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18)).

`xlc-runner test` runs tests that are already on the PC, without a coordinator.

Out of scope for the MVP:

- Running Apple's Simulator on Linux.
- Compiling Apple platform apps on Linux. [Issue #8](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/8) investigates xtool separately. Apple's agreements prohibit using its SDKs on other computers, so read [Licensing](docs/licensing.md) first.

## Components

| Component | Planned responsibility | Status |
| --- | --- | --- |
| Core | Shared types for jobs, capabilities, artifacts, and results | Types and validation, tested on Linux |
| CLI | Submit jobs and read their status, logs, and results | `xlc` pairs a machine, sends tests that Xcode built, and submits, lists, shows, and cancels jobs. It can wait for a job, and shows its results and the output of the tests |
| Coordinator | Accept jobs and artifacts, queue jobs, and lease devices | Storage of jobs, artifacts, and results, an HTTP API for clients, a socket for a runner, pairing, and the command `xlc-coordinator`. It gives each free iPhone one job |
| Runner | Run jobs on a host and report its capabilities | `xlc-runner serve` takes jobs from the coordinator, `xlc-runner iphone` pairs the iPhone and mounts the disk image, and `xlc-runner test` runs tests from a directory on the PC. `xlc-service` installs both services with their isolation |
| Xcode backend | Build and sign tests on a Mac | Not started |
| SwiftPM backend | Build and test Swift packages | Not started |
| go-ios backend | Run tests on a physical device | Installs the apps, runs unit and UI tests, reads the results, and removes the apps. Tried on an iPhone 15 Pro with iOS 18.5 |
| xtool backend | Experimental builds on Linux | Not started |

The [architecture decision records](docs/adr/README.md) explain how the components fit together. The [issues](https://github.com/zunda-pixel/XcodeLinuxCloud/issues) track progress.

## Build and test the package

These commands check this repository's Swift package. They do not build or test an iOS app.

```sh
swift build
swift test
swift format lint --strict --recursive --parallel Package.swift Sources Tests
```

| Host | Setup | Verified |
| --- | --- | --- |
| Linux | Install the Swift version in [`.swift-version`](.swift-version) and its system packages from [swift.org](https://www.swift.org/install/linux/) | Ubuntu 26.04.1 (x86_64), Swift 6.4.4 |
| macOS | Install an Xcode or Swift toolchain with Swift 6.4 or later | Last on 2026-12-29 at 15d92dd with macOS 27.4 (arm64), Xcode 27.3, and Swift 6.4.4. Two of four runs passed, and one test failed in each of the others ([issue #36](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/36)). Later changes are not verified, because [CI](docs/ci.md#macos) runs only on Linux |

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md). The [documentation index](docs/README.md) lists everything else. Report vulnerabilities as described in [SECURITY.md](SECURITY.md).

## License

[Apache License 2.0](LICENSE)
