# ADR-0005: go-ios adapter

Status: Accepted, 2026-12-24. Updated with results from an iPhone, 2026-12-26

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
- The owner installs it. The runner checks its version and SHA-256 digest at startup, and its OS user cannot change the file. It advertises the device test capability only for versions verified on a real device.
- Start it with an environment that contains only what it needs, because some variables change its listeners.
- Give each job a private temporary directory with a size limit, and delete it with the job.
- Never use `--log-output=-`, `--verbose`, or `--trace` for a job. The output of the test goes to a file of its own in that directory. A run that exceeds the size limit is stopped and ends as `infrastructureError`.

### Reading the result

Never use the exit code as the test result.

A run is complete only if all of these are true:

- go-ios ended by itself with exit code 0.
- Standard output holds exactly one JSON value.
- The log has no `Failed running Xctest` record and no record at level ERROR.
- go-ios ignored no call of the iPhone, except two that are known to be harmless. It logs such a call as `device called local method`. One of them could be the failure of a whole test class ([issue #48](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/48)).
- At least one test case passed or failed. If every test was skipped, the run has shown nothing.
- Every test case has a known status.

| Result | Outcome |
| --- | --- |
| Complete, every case is `passed`, `expected failure`, or `skipped`, and not all are `skipped` | `passed` |
| Complete, and at least one case is `failed` | `testsFailed` |
| Not complete, but a test crashed as described below | `testsFailed` |
| Anything else, including a `stalled` case without a failed one | `infrastructureError` |

**Crashes.** If the process of the test ends, go-ios loses the connection to it. It logs `lost connection to testmanagerd`, and the running test has an empty status. A pulled cable leaves exactly the same records, so go-ios alone cannot tell the two apart. The adapter therefore looks at the tunnel after the run. A tunnel that starts again has another random address, also if the iPhone is back by then. The address alone is not enough. According to a report upstream, the agent can keep listing a tunnel that is dead ([issue #47](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/47)). The run counts as a crash only if all of these are true:

- The iPhone still answers through the same tunnel as before the run.
- Only the last reported test has no status.
- The log contains no other error. Reports that go-ios could not read before the crash stay unnoticed, because the lost connection replaces that error. The run fails either way.

A test process that something else ended, for example the owner on the iPhone, also counts as a crash. That is a failure that the user can look into, and never a pass. A crash while no test runs stays an `infrastructureError`, because go-ios says nothing about its cause. From its source, go-ios may even wait forever if the app crashes at its launch. The job would then end as `timedOut`.

**Unreadable reports.** go-ios 1.3.2 cannot read some attachments. From its source, the same is true for a failure without a place in the code, for example after an uncaught exception. It continues, but reports the run as failed at the end. A report about a test could be missing, so such a run ends as `infrastructureError`. [Issue #41](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/41) tracks the fix, which no release contains yet.

A job has exactly one test target. The results do not name the target, so one that reported nothing would go unnoticed among several.

### Settings in the `.xctestrun` file

go-ios ignores most settings, and Xcode writes many of them into every file. The Xcode backend sorts them into three groups, and the runner checks the same rules again:

| Group | Examples | Action |
| --- | --- | --- |
| Used | Test selection, arguments, and the environment of the runner of a UI test | Accept, unless go-ios needs the variable itself, or an argument or variable contains one of Xcode's placeholders |
| Known to be harmless if ignored | Attachment lifetime, Xcode's own environment variables such as `OS_ACTIVITY_DT_MODE`, and the checkers for the main thread and for performance that it turns on by default | Accept. Leave out the libraries and variables of the checkers in the file for go-ios |
| Changes what the test does | Environment variables that the user set for unit tests, arguments or environment variables for the app under a UI test, a module name of a UI test that differs from the file name of its bundle, another language or region | Refuse, and name the setting |

A setting in none of the groups is refused, so a new Xcode version cannot change a run silently. The groups cover what Xcode 26.2 to 26.4 wrote into files for devices that are public on GitHub, and the settings that public files from Xcode 27 add. They also cover everything that Xcode 27.3 wrote for a sample of our own.

Two accepted settings need care later:

- Xcode 27 writes `TestInteropMode`. go-ios drops it, and Swift Testing then uses `limited`. For an XCTest, `limited` and `complete` give the same result. In a test written with Swift Testing, a failed `XCTAssert` is only a warning in `limited`. Supporting such tests therefore needs a way to pass the mode on, or a failure could count as passed. `none` and `strict` are refused.
- go-ios always loads the main thread checker and lets it end the process at a report, by reading its source. A problem that Xcode only shows can therefore fail a run. It cannot make a failed test pass.

UI tests that choose their app themselves (`UseUITargetAppProvidedByTests`) are refused until issue #5 has tried one.

Until issue #5 shows that go-ios reports them, tests written with Swift Testing are not supported. Without that check, a run could count as `passed` although some of its tests never appeared.

### The file for go-ios

The runner writes a new `.xctestrun` file that contains only the checked settings, and gives go-ios that one. A difference between our reader and the one in go-ios then has no effect. The new file names the app under a UI test by its `CFBundleName`, because go-ios looks for that name and not for the file name.

### Before and after a run

- List the installed apps first. Refuse the job and name the app if one has the bundle identifier of a bundle in the manifest, or a bundle name that equals the bundle name or file name of one. go-ios could otherwise test the wrong app. The installed app may also be the owner's own copy with real data. Never overwrite or remove an app that a job did not install.
- Refuse a job in which two bundles have the same `CFBundleName`, because go-ios could not tell them apart.
- Install the bundles listed in the manifest. Then list the installed apps again, and continue only if exactly the expected bundle identifiers and names appeared. Start the test after that.
- After every run, stop the test runner and the app under test, uninstall every bundle that the job installed, and check both. This removes the data in their containers. Keychain items and changes outside the app may remain.
- Accept that a process is gone only if the process list is not empty and contains a process that always runs. Otherwise the device becomes unavailable. Read the whole list, because `ps --apps` leaves out the app that hosts the tests.
- Check a removal in the list of apps. `uninstall` reports success also for an app that is not installed.

### Tunnel agent

- Run one agent per device, with an explicit loopback address, port, and private directory for its identity. The ports of two agents must not collide. Every go-ios command for that device uses the port of its agent.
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
| Do UI tests work? | Yes, 3 of 3 runs. The app under test keeps running afterwards |

The first UI test on an iPhone waits until somebody allows UI automation on it. go-ios waits as well and reports nothing. The run after it printed `null` and exited with 0 ([issue #44](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/44)). Setting up a device must therefore include one UI test, with the owner in front of the iPhone.

**Not verified:**

1. Whether a crash alone leaves the records described above. The only run with a crash also contained an attachment. That the tunnel stays the same after a crash is an assumption too.
2. Whether tests written with Swift Testing appear in the results, and how the Xcode backend can detect them.
3. Whether a UI test runs if its module name differs from the file name of its bundle.
4. Whether the disk image must be mounted again after the iPhone restarts, and whether UI automation stays allowed. Whether an image that the Mac mounted stays usable after the iPhone moves to the Linux PC.
5. Whether the iPhone runs development builds without a connection to the internet.
6. What a failure in `class func setUp()`, an expected failure, a performance test, an uncaught exception, a crash at the launch of the app, and a crash of the app under a UI test look like.
