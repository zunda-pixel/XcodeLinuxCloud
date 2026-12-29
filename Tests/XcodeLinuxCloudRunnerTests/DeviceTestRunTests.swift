import Foundation
import Testing
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudRunner

@Suite("Tests on an iPhone, with a program that stands for go-ios", .timeLimit(.minutes(1)))
struct DeviceTestRunTests {
  let fake: FakeGoIOS
  let leases: DeviceLeases

  init() throws {
    fake = try FakeGoIOS()
    leases = try DeviceLeases(directory: fake.root.appending(path: "leases"))
  }

  func run(
    limits: TimeLimits = TimeLimits(queue: 0, preparation: 20, run: 20, cleanup: 20),
    names: (String, String) = ("App", "AppUITests-Runner"), maximumBytes: Int = 1 << 20,
    goIOS: GoIOS? = nil
  ) throws -> DeviceTestRun {
    let artifact = try SampleArtifact(in: fake.root, names: names)
    var run = DeviceTestRun(
      goIOS: goIOS ?? fake.goIOS(maximumBytes: maximumBytes), artifact: artifact.url,
      manifest: artifact.manifest, directory: fake.root.appending(path: "run"), leases: leases,
      limits: limits)
    run.pauseAfterLoss = .zero
    run.settlingTime = .milliseconds(500)
    return run
  }

  func expectClean(_ result: DeviceTestRun.Result) throws {
    #expect(result.deviceProblem == nil)
    #expect(fake.installed == ["com.example.Other Other"])
    #expect(try leases.lease(of: FakeGoIOS.udid) == nil)
  }

  @Test("The apps are installed, tested, and removed")
  func success() async throws {
    // The lease has to be on the disk before the first installation.
    try fake.before("install", "ls \"$S\"/../leases | grep -c lease >> \"$S/leases\"")
    try fake.before(
      "runxctest", "cp \"$S\"/../leases/lease-* \"$S/lease\"; cp \"$S/installed\" \"$S/during\"")
    let run = try run()
    let fake = fake
    let result = await run.run {
      #expect(!fake.calls.contains("install"))
      return true
    } onConclusion: { _ in
      #expect(!fake.calls.contains("uninstall"))
    }
    #expect(result.conclusion == JobConclusion(.passed))
    #expect(result.report.cases.count == 1)
    try expectClean(result)
    #expect(
      fake.calls == [
        "info", "apps", "apps", "install", "install", "apps", "tunnel", "runxctest", "apps",
        "uninstall",
        "uninstall", "apps", "ps",
      ])
    #expect(fake.read("during").split(separator: "\n").count == 3)
    #expect(fake.read("leases") == "1\n1\n")
    #expect(
      fake.read("calls").split(separator: "\n").allSatisfy {
        $0.hasSuffix(" --tunnel-info-port=28100")
      })
    #expect(
      try JSONDecoder().decode(DeviceLeases.Lease.self, from: Data(fake.read("lease").utf8))
        .bundles.map(\.string) == [FakeGoIOS.app, FakeGoIOS.runner])
    #expect(try String(contentsOf: run.testLog, encoding: .utf8) == fake.read("tests"))
  }

  @Test("go-ios sees the iPhone and nothing else of this process")
  func environment() async throws {
    _ = try await fake.goIOS().apps(timeout: .seconds(10))
    let variables = Set(
      fake.read("environment").split(separator: "\n").map { $0.prefix { $0 != "=" } })
    #expect(variables.isSuperset(of: ["GO_IOS_UDID", "TMPDIR"]))
    // The shell adds the others.
    #expect(
      variables.isSubset(of: [
        "GO_IOS_UDID", "TMPDIR", "USBMUXD_SOCKET_ADDRESS", "PWD", "SHLVL", "_", "OLDPWD",
        "__CF_USER_TEXT_ENCODING",
      ]))
    #expect(fake.read("environment").contains("GO_IOS_UDID=\(FakeGoIOS.udid)\n"))
    #expect(!fake.read("calls").contains(FakeGoIOS.udid))
  }

  @Test(
    "An app of the job that is already installed stops the job before it changes anything",
    arguments: ["com.example.App Another", "com.example.Another App"])
  func conflict(app: String) async throws {
    try fake.write("installed", app + "\n")
    let result = try await run().run {
      Issue.record("The job asked to start")
      return true
    }
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(result.conclusion.reason?.contains("com.example.App") == true)
    #expect(fake.installed == [app])
    #expect(!fake.calls.contains("install"))
    #expect(try leases.lease(of: FakeGoIOS.udid) == nil)
  }

  @Test("Two apps of one job cannot have the same name")
  func sameNames() async throws {
    let result = try await run(names: ("App", "App")).run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(fake.calls.isEmpty)
  }

  private func runSwiftTesting(
    _ settings: [String: Any] = [:]
  ) async throws -> DeviceTestRun.Result {
    let artifact = try SampleArtifact(
      in: fake.root, unitTests: Data("@rpath/Testing.framework/Testing\0".utf8),
      settings: settings)
    var run = DeviceTestRun(
      goIOS: fake.goIOS(maximumBytes: 64 << 20), artifact: artifact.url,
      manifest: artifact.manifest,
      directory: fake.root.appending(path: "run"), leases: leases,
      limits: TimeLimits(queue: 0, preparation: 20, run: 20, cleanup: 20))
    run.settlingTime = .milliseconds(500)
    run.pauseAfterLoss = .zero
    return await run.run()
  }

  @Test("Tests of XCTest and of Swift Testing in one bundle both have results")
  func swiftTesting() async throws {
    try fake.write(
      "tests",
      (GoIOSTestOutputTests.summary(1) + SwiftTestingLog.sample).replacing("\n", with: "\r\n"))
    let result = try await runSwiftTesting()
    #expect(result.conclusion == JobConclusion(.testsFailed))
    #expect(result.report.cases.count == 25)
    #expect(result.report.cases.count { $0.status == .failed } == 7)
    try expectClean(result)
    let call = fake.read("calls").split(separator: "\n").first { $0.hasPrefix("runtest ") } ?? ""
    #expect(call.contains(" --xctest "))
    #expect(call.contains(" --test-runner-bundle-id=com.example.App "))
    #expect(call.contains(" --xctest-config=AppTests.xctest "))
    // Otherwise a failed assertion of XCTest would only be a warning.
    #expect(call.contains(" --env=SWIFT_TESTING_XCTEST_INTEROP_MODE=complete "))
  }

  @Test("The summary of XCTest is found before a long output of Swift Testing")
  func longSwiftTesting() async throws {
    let start = "◇ Test run started.\n"
    let long = String(repeating: "text of a test\n", count: 400_000)
    try fake.write(
      "tests",
      GoIOSTestOutputTests.summary(1)
        + SwiftTestingLog.sample.replacing(start, with: start + long))
    let result = try await runSwiftTesting()
    #expect(result.conclusion == JobConclusion(.testsFailed))
    #expect(result.report.cases.count == 25)
  }

  @Test("If tests of Swift Testing did not run, the job does not pass")
  func missingSwiftTesting() async throws {
    let result = try await runSwiftTesting()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(result.conclusion.reason?.contains("none of these tests ran") == true)
    try expectClean(result)
  }

  @Test("If tests of Swift Testing ran in a bundle that does not seem to use it, that is unclear")
  func unexpectedSwiftTesting() async throws {
    try fake.write("tests", GoIOSTestOutputTests.summary(1) + SwiftTestingLog.sample)
    let result = await (try run()).run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(result.conclusion.reason?.contains("in a framework") == true)
    try expectClean(result)
  }

  @Test("A crash in a test of Swift Testing is a failed test")
  func crashInSwiftTesting() async throws {
    let end = try #require(SwiftTestingLog.sample.range(of: "✔ Test sleeps() passed"))
    try fake.write(
      "tests", GoIOSTestOutputTests.summary(1) + SwiftTestingLog.sample[..<end.lowerBound])
    // `runtest` uses another name than `runxctest`.
    try fake.write(
      "log",
      GoIOSTestOutputTests.lostConnection.replacing("running Xctest", with: "running Xcuitest"))
    let result = try await runSwiftTesting()
    #expect(result.conclusion.outcome == .testsFailed)
    #expect(result.report.cases.last?.methodName == "sleeps()")
    #expect(result.report.cases.last?.status == .crashed)
    try expectClean(result)
  }

  @Test("Settings that Swift Testing would ignore stop the job", arguments: 0..<3)
  func settingsWithSwiftTesting(number: Int) async throws {
    let settings: [[String: Any]] = [
      ["OnlyTestIdentifiers": ["Basics"]], ["SkipTestIdentifiers": ["Basics"]],
      ["CommandLineArguments": ["-a"]],
    ]
    let result = try await runSwiftTesting(settings[number])
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(result.conclusion.reason?.contains("Swift Testing") == true)
    #expect(fake.calls.isEmpty)
  }

  @Test("UI tests that use Swift Testing stop the job before it changes anything")
  func swiftTestingInUITests() async throws {
    let run = try run()
    let bundle =
      "artifact/Debug-iphoneos/AppUITests-Runner.app/PlugIns/AppUITests.xctest/AppUITests"
    // Across the border of the parts in which the file is read.
    try (Data(repeating: 0, count: 1 << 20 - 10) + Data("@rpath/Testing.framework/Testing\0".utf8))
      .write(to: fake.root.appending(path: bundle))
    let result = await run.run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(result.conclusion.reason?.contains("Swift Testing") == true)
    #expect(fake.calls.isEmpty)
  }

  @Test("A locked iPhone cannot run tests, so nothing is installed")
  func locked() async throws {
    try fake.before(
      "info",
      "echo '{\"ProductType\":\"a\",\"ProductVersion\":\"18\",\"PasswordProtected\":true}'; exit")
    let result = try await run().run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(result.conclusion.reason?.contains("locked") == true)
    #expect(!fake.calls.contains("install"))
    try expectClean(result)
  }

  @Test("Without permission to start, nothing changes on the iPhone")
  func notConfirmed() async throws {
    let result = try await run().run { false }
    #expect(result.conclusion == JobConclusion(.cancelled))
    #expect(!fake.calls.contains("install"))
    try expectClean(result)
  }

  @Test("After a failed installation, the first app is removed again")
  func failedInstallation() async throws {
    try fake.before("install", "case $2 in *Runner.app) fail 'no space' ;; esac")
    let result = try await run().run()
    #expect(
      result.conclusion
        == JobConclusion(
          .infrastructureError, reason: "go-ios install failed: no space: for <iPhone>"))
    #expect(!fake.calls.contains("runxctest"))
    try expectClean(result)
  }

  @Test("An app that arrives after the installation was stopped is removed too")
  func lateInstallation() async throws {
    try fake.before(
      "install",
      """
      case $2 in *Runner.app)
        (sleep 0.7; echo "com.example.App App" >> "$S/installed") > /dev/null 2>&1 &
        fail 'stopped' ;;
      esac
      """)
    let result = try await run().run()
    #expect(result.conclusion.outcome == .infrastructureError)
    try await Task.sleep(for: .milliseconds(500))
    try expectClean(result)
  }

  @Test("Tests do not start if the installation replaced an app of the owner")
  func replacedApp() async throws {
    try fake.before(
      "install", "grep -v Other \"$S/installed\" > \"$S/rest\"; mv \"$S/rest\" \"$S/installed\"")
    let result = try await run().run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(!fake.calls.contains("runxctest"))
  }

  @Test("Tests do not start if an installed app has another name than expected")
  func unexpectedName() async throws {
    try fake.before(
      "install",
      """
      case $2 in */App.app) echo 'com.example.App New' >> "$S/installed"; exit ;; esac
      """)
    let result = try await run().run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(!fake.calls.contains("runxctest"))
    try expectClean(result)
  }

  @Test("A cancellation counts while the connection is checked")
  func cancellationDuringCheck() async throws {
    try fake.before("runxctest", "echo > \"$S/started\"")
    try fake.write(
      "result", GoIOSTestOutputTests.suites(GoIOSTestOutputTests.test("testCrashes", "")))
    try fake.write("log", GoIOSTestOutputTests.lostConnection)
    try fake.write("tests", "")
    var run = try run()
    run.pauseAfterLoss = .seconds(50)
    let task = Task { [run] in await run.run() }
    while fake.read("started").isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(500))
    task.cancel()
    let result = await task.value
    #expect(result.conclusion == JobConclusion(.cancelled))
    try expectClean(result)
  }

  @Test("Recovery can be cancelled, and a damaged lease is explained")
  func recoveryProblems() async throws {
    try leases.take(
      .init(bundles: [BundleIdentifier(FakeGoIOS.app)!]),
      of: FakeGoIOS.udid)
    try fake.before("apps", "echo > \"$S/started\"; exec sleep 60")
    let (goIOS, leases) = (fake.goIOS(), leases)
    let task = Task { try await DeviceTestRun.recover(goIOS, leases: leases) }
    while fake.read("started").isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    let start = ContinuousClock.now
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(ContinuousClock.now - start < .seconds(5))
    #expect(try leases.lease(of: FakeGoIOS.udid) != nil)

    try Data("{".utf8).write(
      to: fake.root.appending(path: "leases/lease-\(FakeGoIOS.udid).json"))
    let problem = try await DeviceTestRun.recover(goIOS, leases: leases)
    #expect(problem?.contains("damaged") == true)
    #expect(problem?.contains(FakeGoIOS.udid) == false)
  }

  @Test("Every form of the identifier is hidden, and hostile names take no time")
  func hostileDevice() async throws {
    let form = FakeGoIOS.udid.lowercased()
    try fake.before("install", "fail 'no space on \(form)'")
    let result = try await run().run()
    #expect(result.conclusion.reason == "go-ios install failed: no space on <iPhone>: for <iPhone>")
    try fake.before("install", "")
    let marks = String(repeating: "\u{301}\u{316}", count: 100_000)
    try fake.write("installed", "com.example.Other a\(marks)\n")
    let start = ContinuousClock.now
    #expect(try await fake.goIOS().apps(timeout: .seconds(10)).count == 1)
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @Test("Tests do not start if something else was installed at the same time")
  func unexpectedApp() async throws {
    try fake.before(
      "install", "echo 'com.example.New New' > \"$S/new\"; cat \"$S/new\" >> \"$S/installed\"")
    let result = try await run().run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(!fake.calls.contains("runxctest"))
    #expect(result.deviceProblem == nil)
    // Only the apps of the job are removed.
    #expect(fake.installed.allSatisfy { !$0.contains("com.example.App") })
    #expect(fake.installed.contains("com.example.New New"))
  }

  @Test("A run that takes too long is stopped and cleaned up")
  func timeout() async throws {
    try fake.before("runxctest", "exec sleep 60")
    let result = try await run(
      limits: TimeLimits(queue: 0, preparation: 20, run: 2, cleanup: 20)
    ).run()
    #expect(result.conclusion == JobConclusion(.timedOut))
    try expectClean(result)
  }

  @Test("A cancelled run is stopped and cleaned up")
  func cancellation() async throws {
    try fake.before("runxctest", "echo > \"$S/started\"; exec sleep 60")
    let run = try run()
    let task = Task { await run.run() }
    while fake.read("started").isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    task.cancel()
    let result = await task.value
    #expect(result.conclusion == JobConclusion(.cancelled))
    try expectClean(result)
  }

  /// See issue #49. Many at once, because only some threads block signals.
  @Test("A program receives the signal to end")
  func signals() async throws {
    try fake.before("ps", "exec sleep 60")
    let goIOS = fake.goIOS()
    let start = ContinuousClock.now
    await withTaskGroup { group in
      for _ in 0..<20 {
        group.addTask {
          await #expect(throws: GoIOS.Problem.timedOut) {
            try await goIOS.processes(timeout: .milliseconds(500))
          }
        }
      }
    }
    // Otherwise it would be killed after five seconds.
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @Test("A program that ignores the signal to end is killed")
  func stubborn() async throws {
    try fake.before(
      "runxctest", "trap '' TERM; echo $$ > \"$S/started\"; while :; do sleep 0.1; done")
    let run = try run()
    let task = Task { await run.run() }
    while fake.read("started").isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    task.cancel()
    let result = await task.value
    #expect(result.conclusion == JobConclusion(.cancelled))
    let id = try #require(Int32(fake.read("started").trimmingCharacters(in: .newlines)))
    #expect(kill(id, 0) == -1)
    try expectClean(result)
  }

  @Test("A run that writes too much is stopped and cleaned up")
  func tooMuchOutput() async throws {
    try fake.before(
      "runxctest", "while :; do echo 'a line of the test'; done > \"${3#--log-output=}\"")
    let result = try await run(maximumBytes: 100_000).run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(result.conclusion.reason == "The tests or go-ios wrote too much output")
    // The log still fills its directory, but the commands that clean up have to work.
    try expectClean(result)
  }

  @Test("Results that would need too much memory are refused")
  func tooLargeResults() async throws {
    try fake.before("runxctest", "head -c 67108865 /dev/zero; exit 0")
    let result = try await run(maximumBytes: 256 << 20).run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(result.conclusion.reason == "The tests or go-ios wrote too much output")
    try expectClean(result)
  }

  @Test("A lost connection is a crash only if the iPhone still answers through the same tunnel")
  func lostConnection() async throws {
    try fake.write(
      "result",
      GoIOSTestOutputTests.suites(GoIOSTestOutputTests.test("testCrashes", "")))
    try fake.write("log", GoIOSTestOutputTests.lostConnection)
    try fake.write("tests", "Fatal error: Expected crash\n")
    let crash = try await run().run()
    #expect(crash.conclusion.outcome == .testsFailed)
    #expect(crash.report.cases.map(\.status) == [.crashed])
    try expectClean(crash)

    try fake.write("new-tunnel", FakeGoIOS.tunnel("fd00::2"))
    // Unplugged and connected again, or a dead tunnel that is still listed.
    for script in ["cp \"$S/new-tunnel\" \"$S/tunnel\"", "echo > \"$S/dead\""] {
      try? FileManager.default.removeItem(at: fake.root.appending(path: "run/tests.log"))
      try? FileManager.default.removeItem(at: fake.root.appending(path: "run/job.xctestrun"))
      try fake.write("tunnel", FakeGoIOS.tunnel("fd00::1"))
      try fake.before("runxctest", script)
      // The iPhone answers again when the apps are removed.
      try fake.before("ps", "if [ -f \"$S/dead\" ]; then rm \"$S/dead\"; echo null; exit; fi")
      let lost = try await run().run()
      #expect(
        lost.conclusion
          == JobConclusion(.infrastructureError, reason: "The connection to the iPhone was lost"))
      try expectClean(lost)
    }
  }

  @Test("If an app cannot be removed, the iPhone takes no more jobs until that has worked")
  func failedCleanup() async throws {
    try fake.before("uninstall", "exit 0")
    let result = try await run(
      limits: TimeLimits(queue: 0, preparation: 20, run: 20, cleanup: 2)
    ).run()
    // What happens afterwards does not change the result.
    #expect(result.conclusion == JobConclusion(.passed))
    #expect(result.deviceProblem?.contains("still on the iPhone") == true)
    #expect(try leases.lease(of: FakeGoIOS.udid) != nil)

    #expect(
      try await DeviceTestRun.recover(fake.goIOS(), leases: leases, limit: .seconds(2)) != nil)
    try fake.before("uninstall", "")
    #expect(try await DeviceTestRun.recover(fake.goIOS(), leases: leases) == nil)
    try expectClean(result.withoutProblem)
    // Without a lease, nothing is removed.
    #expect(try await DeviceTestRun.recover(fake.goIOS(), leases: leases) == nil)
  }

  @Test("A program of the job that keeps running makes the iPhone unavailable")
  func leftoverProcess() async throws {
    try fake.before(
      "runxctest", "echo '9 /var/containers/com.example.App/PlugIns/Extension' >> \"$S/running\"")
    let result = try await run(
      limits: TimeLimits(queue: 0, preparation: 20, run: 20, cleanup: 6)
    ).run()
    #expect(result.conclusion == JobConclusion(.passed))
    #expect(result.deviceProblem?.contains("still running") == true)
    // The next start has to notice it too. Otherwise the process would look like one of the owner.
    #expect(
      try await DeviceTestRun.recover(fake.goIOS(), leases: leases, limit: .seconds(2))?
        .contains("still running") == true)
    #expect(try leases.lease(of: FakeGoIOS.udid) != nil)
    // The app of the job is gone, so one with its identifier belongs to the owner now.
    let installed = "com.example.Other Other\ncom.example.App App\n"
    try fake.write("installed", installed)
    try fake.write("running", "1 SpringBoard\n7 App\n")
    #expect(try await DeviceTestRun.recover(fake.goIOS(), leases: leases) == nil)
    #expect(fake.read("installed") == installed)
    #expect(try leases.lease(of: FakeGoIOS.udid) == nil)
  }

  @Test(
    "Marks in a path do not hide a program of the job",
    arguments: [("", "/\u{301}Tool"), ("\u{E9}/", "/Tool")])
  func pathWithMark(directory: String, program: String) async throws {
    try fake.before("apps", "directory='\(directory)'")
    let path = "\(directory.decomposedStringWithCanonicalMapping)com.example.App\(program)"
    try fake.before("runxctest", "echo '9 /var/containers/\(path)' >> \"$S/running\"")
    let result = try await run(
      limits: TimeLimits(queue: 0, preparation: 20, run: 20, cleanup: 6)
    ).run()
    #expect(result.deviceProblem?.contains("still running") == true)
  }

  @Test(
    "An app that makes the list of apps unreadable or too large is removed",
    arguments: ["echo 'json: NaN'", "head -c 2000000 /dev/zero; sleep 1"])
  func unreadableList(script: String) async throws {
    try fake.before(
      "apps", "if grep -q com.example.App \"$S/installed\"; then \(script); exit; fi")
    let result = await (try run()).run()
    #expect(result.conclusion.outcome == .infrastructureError)
    try expectClean(result)
  }

  @Test("Apps that make the list of apps slow are removed")
  func slowList() async throws {
    try fake.before(
      "apps", "if grep -q com.example.App \"$S/installed\"; then exec sleep 60; fi")
    var goIOS = fake.goIOS()
    goIOS.listPatience = .seconds(3)
    let result = await (try run(goIOS: goIOS)).run()
    #expect(result.conclusion == JobConclusion(.timedOut))
    try expectClean(result)
  }

  @Test("After a cable was pulled, a new copy that the owner has installed stays")
  func copyOfOwner() async throws {
    try fake.before("uninstall", "fail 'no device'")
    let result = try await run(
      limits: TimeLimits(queue: 0, preparation: 20, run: 20, cleanup: 2)
    ).run()
    #expect(result.deviceProblem != nil)
    try fake.before("uninstall", "")
    // Another installation has another directory.
    // The first answer cannot be read, which is no reason to remove it without looking.
    try fake.before(
      "apps",
      "directory=new-; if [ ! -f \"$S/again\" ]; then echo > \"$S/again\"; echo '?'; exit; fi")
    try fake.write("installed", "com.example.Other Other\ncom.example.App App\n")
    #expect(try await DeviceTestRun.recover(fake.goIOS(), leases: leases) == nil)
    #expect(fake.installed.count == 2)
    #expect(try leases.lease(of: FakeGoIOS.udid) == nil)
  }

  @Test("One strange entry does not hide the other apps")
  func strangeApp() throws {
    let list = #"[{"CFBundleName":5},{"CFBundleIdentifier":"a","CFBundleName":5,"Path":"/p"}]"#
    let apps = try JSONDecoder().decode([GoIOS.App].self, from: Data(list.utf8))
    #expect(apps.map(\.identifier) == ["", "a"])
    #expect(apps.map(\.name) == [nil, nil])
    #expect(apps.map(\.path) == [nil, "/p"])
  }

  /// A job chooses the names of its programs. The processes of the system start again now and then.
  @Test("A program of the system with the name of one of the job does not keep the iPhone busy")
  func sameName() async throws {
    try fake.before(
      "install", "echo '99 /usr/libexec/App' >> \"$S/running\"; fail 'not signed'")
    let result = await (try run()).run()
    #expect(result.conclusion.outcome == .infrastructureError)
    try expectClean(result)
  }

  @Test("The time to prepare also limits how long the coordinator may take to answer")
  func slowAnswer() async throws {
    let result = try await run(
      limits: TimeLimits(queue: 0, preparation: 2, run: 20, cleanup: 5)
    ).run(confirmStart: {
      try await Task.sleep(for: .seconds(50))
      return true
    })
    #expect(result.conclusion == JobConclusion(.timedOut))
    try expectClean(result)
  }

  @Test("An app that the owner installs before the answer of the coordinator stays")
  func appDuringQuestion() async throws {
    let installed = "com.example.Other Other\ncom.example.App App\n"
    let result = try await run().run(confirmStart: { [fake] in
      try fake.write("installed", installed)
      return true
    })
    #expect(result.conclusion.reason?.contains("already on the iPhone") == true)
    #expect(fake.read("installed") == installed)
    #expect(try leases.lease(of: FakeGoIOS.udid) == nil)
  }

  @Test("A job cannot replace the lease of an earlier one")
  func secondLease() async throws {
    let lease = DeviceLeases.Lease(bundles: [BundleIdentifier("com.example.Old")!])
    try leases.take(lease, of: FakeGoIOS.udid)
    let result = await (try run()).run()
    #expect(result.conclusion.outcome == .infrastructureError)
    #expect(try leases.lease(of: FakeGoIOS.udid) == lease)
    #expect(!fake.read("calls").contains("install"))
  }

  @Test("The reason of a file error contains no path")
  func fileError() throws {
    let url = URL(filePath: "/nonexistent-directory/file")
    let error = #expect(throws: (any Error).self) {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }
    #expect(try !DeviceTestRun.describe(#require(error)).contains("nonexistent"))
    let readError = #expect(throws: (any Error).self) { try Data(contentsOf: url) }
    #expect(try !DeviceTestRun.describe(#require(readError)).contains("nonexistent"))
  }

  @Test("Only one process can hold the leases, and only the known program is accepted")
  func safety() throws {
    #expect(throws: (any Error).self) {
      try DeviceLeases(directory: fake.root.appending(path: "leases"))
    }
    #expect(throws: GoIOS.Problem.unknownProgram) {
      try GoIOS.verifiedCopy(of: fake.executable, in: fake.root.appending(path: "work"))
    }
  }

  @Test("The tunnel exists only during the operation")
  func tunnel() async throws {
    try FileManager.default.removeItem(at: fake.root.appending(path: "state/tunnel"))
    try fake.write("new-tunnel", FakeGoIOS.tunnel("fd00::1"))
    let agent = TunnelAgent(
      executable: fake.executable, udid: FakeGoIOS.udid,
      directory: fake.root.appending(path: "work"))
    let fake = fake
    try await agent.withTunnel { #expect(!fake.read("tunnel").isEmpty) }
    #expect(fake.read("tunnel").isEmpty)
    #expect(!fake.read("calls").contains(FakeGoIOS.udid))
  }

  @Test("If the agent ends at once, its reason is known without waiting")
  func failedAgent() async throws {
    try FileManager.default.removeItem(at: fake.root.appending(path: "state/tunnel"))
    try fake.before(
      "tunnel", "if [ $2 = start ]; then echo \"$*\" > \"$S/start\"; fail 'address in use'; fi")
    let agent = TunnelAgent(
      executable: fake.executable, udid: FakeGoIOS.udid,
      directory: fake.root.appending(path: "work"))
    await #expect(
      throws: GoIOS.Problem.failed(
        "The tunnel to the iPhone ended at once: address in use: for <iPhone>")
    ) {
      try await agent.withTunnel { Issue.record("There is no tunnel") }
    }
    // Without this option it would need root and create a network interface.
    #expect(fake.read("start").contains(" --userspace "))
  }

  @Test("An agent that finds no iPhone is ended")
  func noTunnel() async throws {
    try FileManager.default.removeItem(at: fake.root.appending(path: "state/tunnel"))
    let agent = TunnelAgent(
      executable: fake.executable, udid: FakeGoIOS.udid,
      directory: fake.root.appending(path: "work"))
    try fake.before("tunnel", "if [ $2 = start ]; then echo $$ > \"$S/started\"; exec sleep 60; fi")
    await #expect(throws: GoIOS.Problem.self) {
      try await agent.withTunnel(timeout: .seconds(1)) { Issue.record("There is no tunnel") }
    }
    let id = try #require(Int32(fake.read("started").trimmingCharacters(in: .newlines)))
    #expect(kill(id, 0) == -1)
  }
}

extension DeviceTestRun.Result {
  fileprivate var withoutProblem: Self {
    Self(conclusion: conclusion, report: report, deviceProblem: nil)
  }
}
