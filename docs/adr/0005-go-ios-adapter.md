# ADR-0005: go-ios adapter

Status: Accepted, 2026-12-24. Updated with results from an iPhone, 2026-12-29

## Context

The runner needs to install apps and run XCTest on an iPhone from Linux. go-ios (MIT) does both.

The facts below come from reading the source of [go-ios v1.3.2](https://github.com/danielpaulus/go-ios/tree/v1.3.2), the latest release on 2026-12-24. [Verified](#verified) lists what [issue #5](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/5) has confirmed on an iPhone.

**Running tests** ([`cmd_device_testing.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/cmd_device_testing.go), [`xctestrunutils.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/ios/testmanagerd/xctestrunutils.go))

- `runxctest` reads an `.xctestrun` file of format version 1 or 2. It does not install anything.
- `runxctest` and `runtest` **exit with 0 even if tests fail or the connection is lost**. A failed run is logged as `Failed running Xctest` at level INFO, not ERROR.
- The results are one JSON value on standard output, printed when the run ends. With `--log-output=-`, the output of the test goes to the same place.
- Neither command handles signals. Stopping go-ios prints no results and skips the step that kills the test process on the device.
- go-ios reads only ten settings per test target and drops the rest. For unit tests, it also drops the environment variables. For UI tests, it gives them to the test runner, including those meant for the app under test. From a version 1 file, it runs only one target.
- It finds the app under a UI test by comparing `CFBundleName` with the file name, among all apps installed by the user.
- A test case gets the status `stalled` when the main thread of the app hangs. go-ios then ignores a later `passed`, so the real result is unknown.
- The results name test suites and classes, but not the test target.
- Attachments go to the system's temporary directory.

**Checking processes** ([`main.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/main.go), [`cmd_device_apps.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/cmd_device_apps.go))

- `ps` and `kill` ignore an error from the process list. A broken connection looks the same as "the process is gone".

**Tunnel for iOS 17 and later** ([`cmd_tunnel.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/cmd_tunnel.go), [`tunnel_api.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/ios/tunnel/tunnel_api.go), [`userspace_tunnel.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/ios/tunnel/userspace_tunnel.go))

- A tunnel agent must run. It needs `CAP_NET_ADMIN`, unless it uses `--userspace`, which works only on iOS versions later than 17.4.0.
- The agent has an HTTP interface without authentication, which lists devices and can stop the agent. With `--userspace` it also opens a TCP proxy to the device, on a loopback port that increases with each attempt to start a tunnel. That proxy has no authentication either. Without `--userspace`, it creates a network interface that local processes can use.
- The help text gives 28100 as the default port. The code uses 60105.
- Without `--pair-record-path`, the agent writes its private identity to the working directory. The file is readable by every local user.

**Developer disk image** ([`imagedownloader.go`](https://github.com/danielpaulus/go-ios/blob/v1.3.2/ios/imagemounter/imagedownloader.go))

- `image auto` downloads Apple's image from third parties: `deviceboxhq.com` for iOS 17 and later, and a personal GitHub repository for older versions. The code compares no checksum.
- It exits with 0 if the download fails.

## Decision

### Supported devices

The MVP supports iOS 18 and later. Older versions use other code paths in go-ios, with different error reports.

### Starting go-ios

- Run it as a child process with an argument array. Write options as `--name=value` and check bundle identifiers first, so that no value can turn into an option.
- Name the device in every command through the variable `GO_IOS_UDID`, because other users can read arguments. Never start go-ios without it, or it picks the first device that it finds.
- The owner installs it. The runner copies it into a private directory at startup, checks the SHA-256 digest of the copy, and starts only the copy. Nobody can then replace the program after the check. It advertises the device test capability only for versions verified on a real device.
- Start it with an environment that contains only what it needs, because some variables change its listeners.
- Give each job a private temporary directory with a size limit, and delete it with the job.
- Never use `--log-output=-`, `--verbose`, or `--trace` for a job. The output of the test goes to a file of its own in that directory. A run that exceeds the size limit is stopped and ends as `infrastructureError`.

### Reading the result

Never use the exit code as the test result. The results of go-ios are not enough either. It drops a failure of a whole test class without a trace, for example `XCTFail` in `class func setUp()` ([issue #48](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/48)). XCTest itself counts every test and every failure, and prints a summary at the end of its output, which go-ios writes to the file in `--log-output`. Both have to agree.

A run is complete only if all of these are true:

- go-ios ended by itself with exit code 0, and standard output holds exactly one JSON value.
- The log has no record at level ERROR, and no `Failed running Xctest` record except the two described below. `runtest` writes `Xcuitest` instead.
- The output of the tests has the summary of the suite `All tests` or `Selected tests`.
- The number of test cases and of skipped ones is the same in the results and in the summary. If a case has failed, the summary has a failure. For a bundle with [Swift Testing](#swift-testing), this is about the first cases of go-ios, because XCTest runs its own tests first.
- Every test case has a known status.

| Result | Outcome |
| --- | --- |
| Complete, no failure in the summary, and at least one case is `passed` or `expected failure` | `passed` |
| Complete, and at least one failure in the summary | `testsFailed`, also if no single case has failed |
| Not complete, but a test crashed as described below | `testsFailed` |
| Anything else, including a `stalled` case without a failure, and a run in which every test was skipped | `infrastructureError` |

A selected test that does not exist goes unnoticed, as with Xcode, unless it was the only one. The code under test can print a false summary. It could just as well contain tests that never fail, so this fools only its own author.

**Unreadable reports.** go-ios 1.3.2 cannot read some reports of a test, such as an attachment without `userInfo` or the crash of the app under a UI test. It continues, and logs `Failed running Xctest` with `Unarchive:` at the end. If the numbers match, nothing important is missing, and the run counts. [Issue #41](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/41) tracks the fix in go-ios, which no release contains yet.

**Crashes.** If the process of the test ends, go-ios loses the connection to it. It logs `lost connection to testmanagerd`, the running test has an empty status, and there is no summary. A pulled cable leaves exactly the same records, so go-ios alone cannot tell the two apart. The adapter therefore looks at the tunnel after the run. A tunnel that starts again has another random address, also if the iPhone is back by then. The address alone is not enough. According to a report upstream, the agent can keep listing a tunnel that is dead ([issue #47](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/47)). The run counts as a crash only if both are true:

- The iPhone still answers through the same tunnel as before the run.
- Only the last reported test has no status.

A test process that something else ended, for example the owner on the iPhone, also counts as a crash. That is a failure that the user can look into, and never a pass. A crash while no test runs stays an `infrastructureError`, because go-ios says nothing about its cause. From its source, go-ios may even wait forever if the app crashes at its launch. The job would then end as `timedOut`.

A job has exactly one test target. The results do not name the target, so one that reported nothing would go unnoticed among several.

### Settings in the `.xctestrun` file

go-ios ignores most settings, and Xcode writes many of them into every file. The Xcode backend sorts them into three groups, and the runner checks the same rules again:

| Group | Examples | Action |
| --- | --- | --- |
| Used | Test selection, arguments, and the environment of the runner of a UI test | Accept, unless go-ios needs the variable itself, or an argument or variable contains one of Xcode's placeholders |
| Known to be harmless if ignored | Attachment lifetime, Xcode's own environment variables such as `OS_ACTIVITY_DT_MODE`, and the checkers for the main thread and for performance that it turns on by default | Accept. Leave out the libraries and variables of the checkers in the file for go-ios |
| Changes what the test does | Environment variables that the user set for unit tests, arguments or environment variables for the app under a UI test, another language or region, a single test to skip | Refuse, and name the setting |

A setting in none of the groups is refused, so a new Xcode version cannot change a run silently. The groups cover what Xcode 26.2 to 26.4 wrote into files for devices that are public on GitHub, and the settings that public files from Xcode 27 add. They also cover everything that Xcode 27.3 wrote for a sample of our own.

Two accepted settings need care later:

- Xcode 27 writes `TestInteropMode`. go-ios drops it. For an XCTest, `limited` and `complete` give the same result. A test written with Swift Testing gets the mode in another way, described [below](#swift-testing). `none` and `strict` are refused.
- go-ios always loads the main thread checker and lets it end the process at a report, by reading its source. A problem that Xcode only shows can therefore fail a run. It cannot make a failed test pass.

UI tests that choose their app themselves (`UseUITargetAppProvidedByTests`) are refused until issue #5 has tried one.

One thing that go-ios leaves out without a word is refused before the upload and again on the runner:

- **Single tests to skip** ([issue #50](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/50)). They run anyway. Skipping a whole class works.

### Swift Testing

XCTest runs the tests written with [Swift Testing](https://github.com/swiftlang/swift-testing) itself after its own ones, also when go-ios started it. Four differences to Xcode need care ([issue #51](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/51)). All of them were seen on an iPhone 15 Pro with iOS 18.5 and tests of Xcode 27.3.

- **The results of go-ios are incomplete.** They leave out functions that belong to no suite, shorten the names in nested suites, and lose the status of a test after a nested suite ([issue #65](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/65)). The output of the tests contains everything. The runner reads it and accepts it only if every test that started has ended, the last line has the same numbers of tests, suites, and issues, and at least one test ran. go-ios must not know a failed or stalled test that contradicts it. It does not know the display name of a test, so it cannot always tell which one it was. An issue that belongs to no test fails the job. The format of the output is no public interface. It comes from `Event.HumanReadableOutputRecorder` in the source of Swift Testing. If a new version changes it, the numbers no longer fit, and runs become unclear.
- **A failed `XCTAssert` in such a test is only a warning.** Without a mode, XCTest uses `limited`, and the test passes. The runner therefore starts these bundles with `runtest`, which can set `SWIFT_TESTING_XCTEST_INTEROP_MODE` to the value in the `.xctestrun` file. With `complete`, the test failed as in Xcode. `runxctest` gives no variable to a unit test.
- **A selection does not work.** With `OnlyTestIdentifiers`, none of these tests runs. `SkipTestIdentifiers` has no effect on them. Neither leaves a trace. A bundle that uses Swift Testing is refused with either setting, and also with arguments for the app, because `runtest` knows none.
- **UI tests were not tried**, so they are refused if they use Swift Testing.

If the app ends early, the last test that started and did not end counts as crashed, like for XCTest. A bundle that links `Testing.framework` and runs no such test gives an error, because nobody can tell whether tests are missing. The same is true if at least one such test runs in a bundle that does not seem to use Swift Testing, because its frameworks are not searched.

The output is untrusted. The reader has limits for lines, tests, and text, works without regular expressions, and stops after a cancellation or 60 seconds. Two harmless things still make a run unclear: a line break in the name of a test, and more than 200 tests that run at the same time.

The tests ran one after another on the iPhone, although Xcode runs them in parallel by default. If they overlapped, the report could name the wrong suite for a test.

### The file for go-ios

The runner writes a new `.xctestrun` file that contains only the checked settings, and gives go-ios that one. A difference between our reader and the one in go-ios then has no effect. The new file names the app under a UI test by its `CFBundleName`, because go-ios looks for that name and not for the file name.

### Before and after a run

- Refuse a locked iPhone, because it starts no app. go-ios would only say that it got no process ID.
- List the installed apps first. Refuse the job and name the app if one has the bundle identifier of a bundle in the manifest, or the bundle name of one. The file name does not matter, because go-ios gets only the bundle name. go-ios could otherwise test the wrong app. The installed app may also be the owner's own copy with real data. Never overwrite or remove an app that a job did not install.
- Refuse a job in which two bundles have the same `CFBundleName`, because go-ios could not tell them apart.
- Install the bundles listed in the manifest. Then list the installed apps again, and continue only if exactly the expected bundle identifiers and names appeared and no other app is missing. Start the test after that.
- After every run, uninstall every bundle that the job installed. That also ends its processes. Check both afterwards. A process belongs to the job if its program is in the directory where the iPhone stored one of these apps. Its name decides nothing, because a job can choose the name of a program of the system. This removes the data in their containers. Keychain items and changes outside the app may remain.
- If an installation was stopped, watch the list of apps for ten more seconds before giving up the lease. The iPhone could still finish it. Whether it does is unknown.
- As soon as the apps are gone for good, the lease forgets them. If a process keeps running, later attempts only wait for its end, and an app that the owner installs in the meantime stays.
- List the installed apps again after the coordinator has allowed the start, because its answer can take a while.
- The lease remembers where the iPhone stored the apps. Every installation has a directory of its own, so a copy that the owner installs after a cable was pulled stays. If the installation itself was interrupted, or the list could not be checked after it, the place is unknown. The next cleanup then removes every app with an identifier of the job, also a copy of the owner. It names the apps while it does so.
- `ios apps` prints the whole `Info.plist` of every app as JSON. Refuse an app whose name is no text, or that contains a number or a date that JSON cannot express, because the whole list could become unreadable. Also refuse a job with more than 50 apps, or whose `Info.plist` files have more than 4 MB. If the list is unreadable, too large, or too slow anyway while an interrupted installation is cleaned up, uninstall the apps of the job without looking. Their processes cannot be checked then, because nobody knows the place of the apps. After a complete installation, try again instead, because the list could be read in time with these apps in it.
- Accept that a process is gone only if the process list is not empty and contains a process that always runs. Otherwise the device becomes unavailable. Read the whole list, because `ps --apps` leaves out the app that hosts the tests.
- Check a removal in the list of apps. `uninstall` reports success also for an app that is not installed.

### Tunnel agent

- Run one agent per device and job, with an explicit loopback address, port, and private directory for its identity. The ports of two agents must not collide. Every go-ios command for that device uses the port of its agent.
- Use `--userspace`. It works for whole runs, without root and in a network namespace that has only loopback.
- Stop the agent with a signal. `tunnel stopagent` ignores the port of the agent ([issue #45](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/45)).
- Restrict access to the agent and its proxy as [ADR-0004](0004-trust-boundaries.md) requires.

### Developer disk image

The owner allows a copy from their own Xcode and a download from a third party, see [Licensing](../licensing.md). Prefer them in this order:

1. Xcode on the Mac mounts the image, if issue #5 shows that it stays usable after the iPhone moves.
2. go-ios mounts a copy from the owner's Xcode with `image mount`.
3. The owner downloads an image from a third party, compares its SHA-256 digest with a copy from Xcode if possible, records it, and mounts the image with `image mount`. A recorded digest alone shows only that the file did not change later, not that it is genuine.

go-ios asks `gs.apple.com` for a signature when it mounts the image. That server uses a certificate of Apple's own root, which Ubuntu does not trust. Never turn verification off. As a [workaround](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/46), give this one command the certificate of `Apple Root CA` in `SSL_CERT_FILE`, and an empty directory in `SSL_CERT_DIR`, so that it trusts nothing else. Its SHA-256 fingerprint is `B0:B1:73:0E:CB:C7:FF:45:05:14:2C:49:F1:29:5E:6E:DA:6B:CA:ED:7E:2C:68:C5:BE:91:B5:A1:10:01:F0:24`.

The runner never calls `image auto`, because it checks no digest and hides a failed download. Mounting is part of setting up a device, not of a job. The health check of a device covers it.

## Alternatives

- **Link go-ios as a Go library.** It has richer types and accepts a cancellation context, but it adds a Go toolchain and a C bridge to a Swift project. A small Go helper is the fallback if the command line proves too limited.
- **The go-ios REST API.** Its README calls it experimental, and it would be another network service to protect.
- **[pymobiledevice3](https://github.com/doronz88/pymobiledevice3).** Capable and active, but licensed under GPL-3.0 and dependent on a Python environment. It remains an option for comparison in issue #5.
- **Keep the apps installed between jobs.** Faster, but data and leftover apps of one job could affect the next.

## Consequences

- The adapter depends on the text that go-ios logs, so each go-ios update needs a run on a real device.
- Users get JSON results and logs, not an `.xcresult` bundle.
- Every job pays for an installation and a removal.
- A developer who has the app under test on the same iPhone must remove it before running a job.

### Verified

On 2026-12-26 with an iPhone 15 Pro (`iPhone16,1`) on iOS 18.5 (22F76), go-ios 1.3.2, usbmuxd 1.1.1, and Ubuntu 26.04.1 (x86_64), without root. The tests and the disk image came from Xcode 27.3. [Issue #5](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/5) has the details.

| Question | Answer |
| --- | --- |
| Which status does a skipped test get? | `skipped`, without the message |
| What remains after go-ios is stopped with SIGINT, SIGTERM, or SIGKILL? | No output. The process of the test was gone 2 s later, and the next run worked |
| What happens after the cable is pulled? | go-ios ends within a second, with exit code 0 and the records described above. `usbmuxd` ends too. After reconnecting, both work again without help, and the disk image is still mounted |
| Does `--userspace` work for a whole run, without root? | Yes, for up to 60 s, in a network namespace with only loopback |
| Does a healthy run log a record at level ERROR? | No, in 13 recorded runs |
| Do UI tests work? | Yes, also if the module name differs from the file name of the bundle. The app under test keeps running afterwards |
| What does a crash leave behind? | The records described above. The iPhone still answered through the same tunnel |
| What do an expected failure, `measure`, a thrown error, and an `NSException` look like? | As expected, with the right numbers in the summary |
| What does `class func setUp()` with `XCTFail` look like? | Only `passed` tests. The summary counts the failure |
| Do tests written with Swift Testing appear? | Yes, if no test is selected. The output has all of them, the results only those in a suite. An earlier version of this table said no, because every run had selected tests |
| Does removing an app end its processes? | Yes, in every run |

The first UI test on an iPhone waits until somebody allows UI automation on it. go-ios waits as well and reports nothing. The run after it printed `null` and exited with 0 ([issue #44](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/44)). Setting up a device must therefore include one UI test, with the owner in front of the iPhone.

On 2026-12-29, the iPhone asked for its passcode, although "Enable UI Automation" was on. Without an answer, XCTest gave up after 60 s with "Timed out while enabling automation mode", and go-ios reported that. The runner turns it into a text that says what to do. Afterwards, two runs in a row worked, and one more 20 minutes later, after a restart of the PC. On 2026-12-30, ten and a half hours after that, the iPhone asked again, and the run worked because the owner entered the passcode in time. In between, the cable had been unplugged. Whether the time, the cable, or something else makes the iPhone ask is unknown. On 2027-01-02, it asked once more. Since the run before, the iPhone had restarted and three days had passed, so this does not show which of the two was the reason. UI tests can therefore need somebody at the iPhone again at any time.

After the restart of the iPhone on 2026-12-30, the iPhone did not answer until `usbmuxd` was restarted as well ([issue #79](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/79)), and the disk image was no longer mounted. After mounting it again, unit tests ran, and UI tests ran after the question for the passcode.

**Not verified:**

1. Whether a restart of the iPhone alone makes it ask for the passcode before UI tests. Whether an image that the Mac mounted stays usable after the iPhone moves to the Linux PC.
2. Whether the iPhone runs development builds without a connection to the internet.
3. What a crash at the launch of the app looks like.
4. Whether the summary of XCTest looks the same with other versions of iOS and Xcode. If not, runs end as `infrastructureError`.
