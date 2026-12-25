# ADR-0006: Swift packages

Status: Accepted, 2026-12-24

## Context

The components need argument parsing, child processes, HTTP on both sides, and SHA-256 on macOS and Linux.

## Decision

| Package | Version tried | Used by | Why |
| --- | --- | --- | --- |
| [swift-argument-parser](https://github.com/apple/swift-argument-parser) | 1.8.2 | CLI, coordinator, runner | Standard choice for Swift command-line tools |
| [swift-subprocess](https://github.com/swiftlang/swift-subprocess) | 1.0.3 | Backends | Structured cancellation, and signals to a whole process group |
| [Hummingbird](https://github.com/hummingbird-project/hummingbird) with HummingbirdTLS | 2.29.0 | Coordinator | HTTP server with streaming request bodies, built on SwiftNIO |
| [AsyncHTTPClient](https://github.com/swift-server/async-http-client) | 1.37.1 | CLI, runner | Streaming uploads on macOS and Linux |
| [swift-crypto](https://github.com/apple/swift-crypto) | 5.4.0 | Core | SHA-256 with one API on both platforms |
| [swift-certificates](https://github.com/apple/swift-certificates) | 1.23.1 | Coordinator | Creates the self-signed certificate of [ADR-0007](0007-authentication-and-isolation.md). Hummingbird already pulls it in |
| [SwiftNIO](https://github.com/apple/swift-nio), [SwiftNIO Extras](https://github.com/apple/swift-nio-extras), and [SwiftNIO SSL](https://github.com/apple/swift-nio-ssl) | 2.106.1, 1.35.5, and 2.39.1 | Coordinator, CLI, runner | Byte buffers, HTTP types, and the TLS configuration of Hummingbird and AsyncHTTPClient |
| [swift-http-types](https://github.com/apple/swift-http-types), [swift-log](https://github.com/apple/swift-log), and [Swift Service Lifecycle](https://github.com/swift-server/swift-service-lifecycle) | 1.9.0, 1.18.0, and 2.13.0 | Coordinator | Part of the interface of Hummingbird |

The license file of each of these packages, and of every package they pull in, is the Apache License 2.0. Some bundle code under other licenses. SwiftNIO names MIT and BSD code in its notices, and SwiftNIO SSL contains BoringSSL. A binary release must include those notices, see [issue #15](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/15).

SwiftNIO comes with Hummingbird. We do not write our own network handlers on top of it, except where Hummingbird leaves a gap that a stranger could use. The only one so far, `ConnectionGuard`, closes connections that would use up memory or never end.

### Rules

- Add a package in the PR that first uses it, not before.
- Commit `Package.resolved`. CI builds with `--force-resolved-versions`, so that it uses exactly those versions.
- Wait seven days after a release before adopting it, except for a fix with a published security advisory. This gives others time to notice a bad release. SwiftPM resolves to the newest version, so check the dates of all packages in `Package.resolved`, also of those that others pull in, and choose an older version with `swift package resolve <package> --version <version>` where needed.
- A package that this ADR does not list needs an update to the ADR. Check its license and what it pulls in.

### Verified

On 2026-12-24, a throwaway program used these versions, except swift-certificates, with Swift 6.4.4 on Ubuntu 26.04.1 (x86_64). It has not been tried on macOS.

- A streamed upload of 256 MiB to a local Hummingbird server passed its SHA-256 check. The server rejected the same upload under a wrong digest. The connection had no TLS. [ADR-0007](0007-authentication-and-isolation.md) lists a later test with TLS.
- Cancelling a child process left its own child running, unless the signal went to the whole process group (`toProcessGroup`).
- After a cancellation, `run` with discarded output returned a normal result with the signal as its status, and threw no error.

Two rules for the backends follow:

- Set both `toProcessGroup` and `createSession`. The documentation of swift-subprocess requires the second, because the group would otherwise include the caller.
- Check for cancellation explicitly, or a cancelled job gets the wrong outcome.

## Alternatives

- **Plain SwiftNIO.** Fewer packages, but we would maintain HTTP routing and body handling ourselves.
- **URLSession.** Built in on macOS. On Linux it is a separate implementation, so the CLI and the runner could behave differently.
- **gRPC.** Good for streaming, but it adds code generation and is harder to inspect with common tools.

## Consequences

- Hummingbird pulls in 23 packages and AsyncHTTPClient 21, mostly the same ones. The CLI, the runner, and the coordinator all carry that weight.
- Hummingbird needs macOS 14 or later. Linux is the only supported host for the coordinator in the MVP.
