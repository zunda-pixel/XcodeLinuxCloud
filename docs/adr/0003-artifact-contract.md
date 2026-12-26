# ADR-0003: Artifact contract

Status: Accepted, 2026-12-24

## Context

`xcodebuild build-for-testing` leaves a products directory with app bundles and an `.xctestrun` file. The runner needs an exact copy of the parts that the test uses. Extracting an archive from another host is a common way to write files outside the target directory, through absolute paths, `..`, or links.

The products are also sensitive:

- A signed app contains `embedded.mobileprovision`, which names the team and, for development profiles, the UDIDs of registered devices.
- The `.xctestrun` file contains environment variables and launch arguments, which may include tokens.

## Decision

### Format

An artifact is a JSON manifest plus the files it lists. There is no archive to extract.

The manifest contains:

- the format version,
- the kind of artifact, which is `ios-device-tests` in the MVP,
- each file's relative path, size, SHA-256 digest, and whether it is executable,
- the path of the `.xctestrun` file,
- the app bundles to install, in order, with their bundle identifiers,
- the Xcode version, the SDK version, and the minimum iOS version.

The manifest's own SHA-256 digest identifies the artifact. A job refers to that digest.

The client creates the manifest. It lists only the `.xctestrun` file and the apps that this file names, with every file in them. Empty directories get lost. The client refuses products that contain a link or any other entry that is not a regular file or a directory. The format has no way to describe one.

### Transfer

- The client uploads each file under its digest. The coordinator computes the digest while it receives the data and discards the file on a mismatch.
- The manifest comes last. It is accepted only if the same client uploaded every file it lists.
- A client can skip a file that it uploaded before. The coordinator never reveals that another client has a file, and never lets a manifest refer to one.
- The coordinator enforces limits while data arrives: size of a file, size of the manifest, number of files, and storage per client. It checks the size of the manifest before it parses it. Files without a manifest expire. The same kinds of limits apply to logs and results from a runner.

### Validation

The runner checks everything again, because it does not rely on the coordinator for file safety. It rejects the whole artifact if any of these is true:

- The format version is unknown, or a size, a digest, or a total limit does not match.
- A path is empty, absolute, or not valid UTF-8, or contains a backslash or a control character.
- A path component is empty, `.`, or `..`, or is longer than 255 bytes, or the whole path is longer than 1024 bytes or has more than 64 components. File names such as `Info.plist` are fine.
- After Unicode normalization and case folding, two paths are equal, or one file's path is a parent of another.
- The `.xctestrun` file is not among the files.
- A bundle to install is listed twice, or is not a directory whose name ends in `.app`, or its `Info.plist` has a different bundle identifier than the manifest.
- The `.xctestrun` file has more than one test target.
- The `.xctestrun` file names a test host, a target app, or a test bundle that is not part of the artifact, or it needs a setting that go-ios ignores, see [ADR-0005](0005-go-ios-adapter.md).

The `Info.plist` and `.xctestrun` files are property lists from an untrusted source. Foundation's readers are unsafe for them. With Swift 6.4.4 on Linux, a file of 71 bytes crashed one, and a file of 163 bytes needed 4 seconds and 1.9 GB. Readers also disagree about unusual files, so a file could name one app during the check and another one later. Therefore:

- Core has its own strict readers. They accept only the layouts that Apple's tools write, limit size, depth, and expansion, and refuse duplicate keys, comments, and unused space.
- No text from another machine may contain more than 30 combining marks in a row. Swift needs a time that grows with the square of their number to compare such a text. This holds for property lists and for all JSON, which must be UTF-8.
- Foundation reads the accepted data again, and both results must agree.
- The runner never passes the client's `.xctestrun` file on. It writes a new one from the checked values, see [ADR-0005](0005-go-ios-adapter.md).

The runner writes into a new directory that only its own user can read. It creates each file exclusively and fails if the file exists. It uses the original bytes of the path, not the normalized form, because the code signature covers file names.

### Lifetime

Artifacts and results are private to the submitting user, the coordinator, and the assigned runner. They are deleted after a retention period, but not while a job needs them. They are never uploaded to a public service such as GitHub Actions artifacts. [Issue #14](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/14) sets the period.

## Alternatives

- **A tar or zip archive.** One request instead of many, but it needs a hardened extractor and sends unchanged files again.
- **An `.ipa` file.** go-ios can install one, but it holds a single app and no `.xctestrun` file, and it is itself an archive.
- **rsync over SSH.** Efficient, but it needs a shell account on the runner.

## Consequences

- Repeated uploads from one client send only changed files.
- Extended attributes are lost.
- On 2026-12-26, the products of a small app with unit and UI tests, built by Xcode 27.3, contained no links. Copied without extended attributes, both apps were installed on an iPhone with iOS 18.5 and ran ([issue #5](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/5)). Whether that holds for apps with embedded frameworks is unknown.
