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
    names: (String, String) = ("App", "AppUITests-Runner"), maximumBytes: Int = 1 << 20
  ) throws -> DeviceTestRun {
    let artifact = try SampleArtifact(in: fake.root, names: names)
    var run = DeviceTestRun(
      goIOS: fake.goIOS(maximumBytes: maximumBytes), artifact: artifact.url,
      manifest: artifact.manifest, directory: fake.root.appending(path: "run"), leases: leases,
      limits: limits)
    run.pauseAfterLoss = .zero
    return run
  }

  func expectClean(_ result: DeviceTestRun.Result) throws {
    #expect(result.deviceProblem == nil)
    #expect(fake.installed == ["com.example.Other Other"])
    #expect(try leases.lease(of: FakeGoIOS.udid) == nil)
  }

  @Test("The apps are installed, tested, and removed")
  func success() async throws {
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
        "info", "apps", "ps", "install", "install", "apps", "tunnel", "runxctest", "apps",
        "uninstall",
        "uninstall", "apps", "ps",
      ])
    #expect(fake.read("during").split(separator: "\n").count == 3)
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

  @Test("Tests that go-ios would leave out stop the job before it changes anything")
  func swiftTesting() async throws {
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
    try fake.before("info", "echo '{\"PasswordProtected\":true}'; exit")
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

    #expect(await DeviceTestRun.recover(fake.goIOS(), leases: leases, limit: .seconds(2)) != nil)
    try fake.before("uninstall", "")
    #expect(await DeviceTestRun.recover(fake.goIOS(), leases: leases) == nil)
    try expectClean(result.withoutProblem)
    // Without a lease, nothing is removed.
    #expect(await DeviceTestRun.recover(fake.goIOS(), leases: leases) == nil)
  }

  @Test("A program of the job that keeps running makes the iPhone unavailable")
  func leftoverProcess() async throws {
    // One with the same name ran before, so it does not belong to the job.
    try fake.before("runxctest", "echo '9 App' >> \"$S/running\"")
    let result = try await run(
      limits: TimeLimits(queue: 0, preparation: 20, run: 20, cleanup: 2)
    ).run()
    #expect(result.conclusion == JobConclusion(.passed))
    #expect(result.deviceProblem?.contains("still running") == true)
    #expect(try leases.lease(of: FakeGoIOS.udid) != nil)
  }

  @Test("Only one process can hold the leases, and only the known program is accepted")
  func safety() throws {
    #expect(throws: (any Error).self) {
      try DeviceLeases(directory: fake.root.appending(path: "leases"))
    }
    #expect(throws: GoIOS.Problem.unknownProgram) { try GoIOS.verify(fake.executable) }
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
