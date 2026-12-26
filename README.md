# XcodeLinuxCloud

A self-hosted system that offloads builds and tests for Apple platform apps to your own Linux PC and physical iPhone.

> [!IMPORTANT]
> This project is at the scaffold stage. It cannot build, transfer, or test an app yet. The only code is the shared types, the coordinator, which accepts jobs that nothing runs yet, and the first commands of the client. Do not use it on a network: the [isolation](docs/adr/0007-authentication-and-isolation.md#isolation-on-the-pc) that it needs cannot be installed yet.

## Planned MVP

1. A Mac runs `xcodebuild build-for-testing` and signs the products. Signing keys stay on the Mac.
2. The Mac sends the signed products to an Ubuntu runner over an authenticated connection on a private network.
3. The runner uses [go-ios](https://github.com/danielpaulus/go-ios) to install the products on a physical iPhone with iOS 18 or later and run the tests.
4. The results and logs return to the Mac.

Step 3 works by hand: on 2026-12-26, unit and UI tests that a Mac had built ran on an iPhone 15 Pro from Linux ([issue #5](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/5)). The command `xlc-runner test` does this for tests that are already on the PC, and `xlc-runner serve` for jobs from the coordinator. Steps 1, 2, and 4 are implemented only in the parts that the table below names, and nobody has tried them between two machines. On one PC, `xlc` has sent such tests through the coordinator to the iPhone.

Out of scope for the MVP:

- Running Apple's Simulator on Linux.
- Compiling Apple platform apps on Linux. [Issue #8](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/8) investigates xtool separately. Apple's agreements prohibit using its SDKs on other computers, so read [Licensing](docs/licensing.md) first.

## Components

| Component | Planned responsibility | Status |
| --- | --- | --- |
| Core | Shared types for jobs, capabilities, artifacts, and results | Types and validation, tested on Linux |
| CLI | Submit jobs and read their status, logs, and results | `xlc` pairs a machine, sends tests that Xcode built, and submits, lists, shows, and cancels jobs. It can wait for a job, and shows its results and the output of the tests |
| Coordinator | Accept jobs and artifacts, queue jobs, and lease devices | Storage of jobs, artifacts, and results, an HTTP API for clients, a socket for a runner, pairing, and the command `xlc-coordinator`. It gives each free iPhone one job |
| Runner | Run jobs on a host and report its capabilities | `xlc-runner serve` takes jobs from the coordinator, and `xlc-runner test` runs tests from a directory on the PC. The isolation of the services is not installed yet |
| Xcode backend | Build and sign tests on a Mac | Not started |
| SwiftPM backend | Build and test Swift packages | Not started |
| go-ios backend | Run tests on a physical device | Installs the apps, runs tests that use XCTest, reads the results, and removes the apps. Tried on an iPhone 15 Pro with iOS 18.5. [Swift Testing](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/51) is not supported |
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
| macOS | Install an Xcode or Swift toolchain with Swift 6.4 or later | Last on 2026-12-26 with macOS 27.4 (arm64), Xcode 27.3, and Swift 6.4.4. Later changes are not verified, because [CI](docs/ci.md#macos) runs only on Linux |

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md). The [documentation index](docs/README.md) lists everything else. Report vulnerabilities as described in [SECURITY.md](SECURITY.md).

## License

[Apache License 2.0](LICENSE)
