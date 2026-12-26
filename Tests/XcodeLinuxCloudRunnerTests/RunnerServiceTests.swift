import Foundation
import Logging
import Testing
import XcodeLinuxCloudClient
import XcodeLinuxCloudCoordinator
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudRunner

/// A real coordinator and a real client. Only the iPhone and go-ios are not real.
final class WholeSystem: Sendable {
  /// The path of a socket has at most 107 bytes.
  let root = URL(filePath: "/tmp").appending(path: "xlc-\(UUID().uuidString.prefix(8))")
  let fake: FakeGoIOS
  let leases: DeviceLeases
  let logger: Logger

  init() throws {
    fake = try FakeGoIOS()
    try fake.write("tunnel", "")
    try FileManager.default.removeItem(at: fake.root.appending(path: "state/tunnel"))
    leases = try DeviceLeases(directory: fake.root.appending(path: "leases"))
    var logger = Logger(label: "test")
    logger.logLevel = .critical
    self.logger = logger
    _ = try Coordinator.setUp(try directories())
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  private func directories() throws -> Coordinator.Directories {
    try Coordinator.Directories(root: root)
  }

  /// Runs a coordinator during the operation. A second call uses the same data.
  func withCoordinator<Result: Sendable>(
    _ operation: (Int) async throws -> Result
  ) async throws -> Result {
    let coordinator = try await coordinator()
    let (ports, continuation) = AsyncStream<Int>.makeStream()
    let service = Task {
      defer { continuation.finish() }
      try await coordinator.run { continuation.yield($0) }
    }
    var iterator = ports.makeAsyncIterator()
    do {
      let result = try await operation(try #require(await iterator.next()))
      service.cancel()
      _ = await service.result
      return result
    } catch {
      service.cancel()
      _ = await service.result
      throw error
    }
  }

  /// The one before may still hold its locks for a moment. A program that another test starts at the
  /// same time holds them too, until it has closed what it inherited.
  private func coordinator() async throws -> Coordinator {
    var attempts = 0
    while true {
      do {
        return try Coordinator(
          directories: directories(), controlDirectory: root.appending(path: "control"),
          runnerDirectory: root.appending(path: "runners"),
          configuration: .init(address: PrivateAddress("127.0.0.1")!, port: 0, limits: .standard),
          logger: logger)
      } catch {
        attempts += 1
        guard attempts < 100 else { throw error }
        try await Task.sleep(for: .milliseconds(20))
      }
    }
  }

  var control: ControlClient { ControlClient(directory: root.appending(path: "control")) }

  /// What the owner does with `pair` on the PC and `xlc pair` on the Mac.
  func pair() async throws -> (PairedCoordinator, Secret) {
    let (texts, text) = AsyncStream<String>.makeStream()
    let (codes, code) = AsyncStream<String>.makeStream()
    async let mac: (PairedCoordinator, Secret) = {
      for await text in texts {
        let pairing = try #require(PairingText(text: text))
        let coordinator = PairedCoordinator(
          address: pairing.address, port: pairing.port, certificate: pairing.certificate)
        let token = try await CoordinatorConnection.withConnection(to: coordinator) {
          try await $0.pair(pairing.secret, name: MachineName("Mac")!) {
            code.yield($0.description)
          }
        }
        return (coordinator, token)
      }
      throw CancellationError()
    }()
    _ = try await control.pair(
      .init(
        showText: { text.yield($0) },
        askForCode: { _, _ in
          for await code in codes { return code }
          return nil
        }, reportWrongCode: {}))
    return try await mac
  }

  func submit(_ coordinator: PairedCoordinator, _ token: Secret) async throws -> JobID {
    let artifact = fake.root.appending(path: "artifact")
    if !FileManager.default.fileExists(atPath: artifact.appending(path: "App.xctestrun").path()) {
      _ = try SampleArtifact(in: fake.root)
    }
    let products = try Products(at: artifact)
    return try await CoordinatorConnection.withConnection(to: coordinator) {
      let id = try await $0.upload(products, token: token) { _ in }
      let work = JobRequest.Work.iOSDeviceTests(artifact: id, deviceRequirements: [:])
      return try await $0.submit(JobRequest(work: work), token: token).job.id
    }
  }

  func ending(
    of job: JobID, _ coordinator: PairedCoordinator, _ token: Secret
  ) async throws -> Job.Ending {
    while true {
      let status = try await CoordinatorConnection.withConnection(to: coordinator) {
        try await $0.job(job, token: token)
      }
      if case .finished(let ending) = status.job.state { return ending }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  func runner(
    _ token: Secret, _ change: (inout Runner.Configuration) -> Void = { _ in }
  ) throws -> Runner {
    let directory = fake.root.appending(path: "runner-\(UUID())")
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    var configuration = Runner.Configuration(
      program: fake.executable, directory: directory, leases: leases)
    configuration.pause = .milliseconds(200)
    configuration.recoveryPause = .milliseconds(200)
    configuration.recoveryLimit = .seconds(3)
    configuration.settlingTime = .milliseconds(200)
    configuration.patienceAtEnd = .seconds(1)
    change(&configuration)
    return Runner(
      connection: RunnerConnection(directory: root.appending(path: "runners"), token: token),
      configuration: configuration, logger: logger)
  }

  /// Runs a runner during the operation.
  func withRunner<Result: Sendable>(
    _ token: Secret, _ change: (inout Runner.Configuration) -> Void = { _ in },
    _ operation: () async throws -> Result
  ) async throws -> Result {
    let runner = try runner(token, change)
    let task = Task { try await runner.run() }
    do {
      let result = try await operation()
      task.cancel()
      try await task.value
      return result
    } catch {
      task.cancel()
      _ = await task.result
      throw error
    }
  }

  func results(
    of job: JobID, _ coordinator: PairedCoordinator, _ token: Secret
  ) async throws -> (TestReport?, Data?) {
    try await CoordinatorConnection.withConnection(to: coordinator) {
      (try await $0.report(of: job, token: token), try await $0.log(of: job, token: token))
    }
  }

  func waitUntilStarted() async throws {
    while fake.read("started").isEmpty { try await Task.sleep(for: .milliseconds(20)) }
  }

  func expectClean() throws {
    #expect(fake.installed == ["com.example.Other Other"])
    #expect(try leases.lease(of: FakeGoIOS.udid) == nil)
    // The agent has ended.
    #expect(fake.read("tunnel").isEmpty)
  }
}

@Suite(
  "Jobs from a Mac to an iPhone, with a program that stands for go-ios", .timeLimit(.minutes(1)))
struct RunnerServiceTests {
  let system: WholeSystem
  init() throws { system = try WholeSystem() }

  @Test("A job of a Mac runs on the iPhone, and its results come back")
  func wholeWay() async throws {
    try await system.withCoordinator { _ in
      let (coordinator, client) = try await system.pair()
      let token = try await system.control.addRunner(named: MachineName("PC")!)
      try await system.withRunner(token) { () async throws in
        // Two of them, one after the other.
        let jobs = [
          try await system.submit(coordinator, client),
          try await system.submit(coordinator, client),
        ]
        for job in jobs {
          let ending = try await system.ending(of: job, coordinator, client)
          #expect(ending.conclusion == JobConclusion(.passed))
          #expect(!ending.isAbandoned)
          let (report, log) = try await system.results(of: job, coordinator, client)
          #expect(report?.cases.map(\.status) == [.passed])
          #expect(log == Data(system.fake.read("tests").utf8))
        }
      }
      try system.expectClean()
      #expect(system.fake.calls.count { $0 == "runxctest" } == 2)
    }
  }

  @Test("A client that waits hears every state, and there may be no results")
  func following() async throws {
    try system.fake.before("info", "if [ ! -f \"$S/ready\" ]; then fail 'not yet'; fi")
    try system.fake.before("install", "sleep 0.5; fail 'no space'")
    try await system.withCoordinator { _ in
      let (coordinator, client) = try await system.pair()
      let token = try await system.control.addRunner(named: MachineName("PC")!)
      let job = try await system.submit(coordinator, client)
      let (states, state) = AsyncStream<CoordinatorConnection.Progress>.makeStream()
      let waiting = Task {
        defer { state.finish() }
        return try await CoordinatorConnection.withConnection(to: coordinator) {
          try await $0.waitForEnd(of: job, token: client, pause: .milliseconds(20)) {
            state.yield($0)
          }
        }
      }
      try await Task.sleep(for: .milliseconds(200))
      try system.fake.write("ready", "")
      try await system.withRunner(token) { () async throws in
        guard case .finished(let ending) = try await waiting.value.job.state else { return }
        #expect(ending.conclusion.outcome == .infrastructureError)
        #expect(ending.conclusion.reason?.contains("no space") == true)
      }
      #expect(
        await states.reduce(into: []) { $0.append($1) }
          == [.phase(.queued), .phase(.assigned), .phase(.running)])
      let (report, log) = try await system.results(of: job, coordinator, client)
      #expect(report == nil)
      #expect(log == nil)
    }
  }

  @Test("A client that waits gives up if the coordinator stays away")
  func patience() async throws {
    let (coordinator, client, job) = try await system.withCoordinator { _ in
      let (coordinator, client) = try await system.pair()
      return (coordinator, client, try await system.submit(coordinator, client))
    }
    await #expect(throws: ClientFailure.self) {
      try await CoordinatorConnection.withConnection(to: coordinator) {
        try await $0.waitForEnd(
          of: job, token: client, patience: .milliseconds(300), pause: .milliseconds(50)
        ) { #expect($0 == .noAnswer) }
      }
    }
  }

  @Test("A cancelled job stops on the iPhone")
  func cancellation() async throws {
    try system.fake.before("runxctest", "echo > \"$S/started\"; exec sleep 60")
    try await system.withCoordinator { _ in
      let (coordinator, client) = try await system.pair()
      let token = try await system.control.addRunner(named: MachineName("PC")!)
      try await system.withRunner(token) { () async throws in
        let job = try await system.submit(coordinator, client)
        try await system.waitUntilStarted()
        let decision = try await CoordinatorConnection.withConnection(to: coordinator) {
          try await $0.cancel(job, token: client)
        }
        #expect(decision == .requested)
        let ending = try await system.ending(of: job, coordinator, client)
        #expect(ending.conclusion.outcome == .cancelled)
        #expect(!ending.isAbandoned)
        try system.expectClean()
      }
    }
  }

  /// Either the answer to `start` or the next instructions tell the runner about it first.
  @Test("A job that is cancelled just before its start counts as cancelled", arguments: 0..<4)
  func cancellationBeforeStart(round: Int) async throws {
    try system.fake.before(
      "apps", "echo > \"$S/started\"; while [ ! -f \"$S/go\" ]; do sleep 0.01; done")
    try await system.withCoordinator { _ in
      let (coordinator, client) = try await system.pair()
      let token = try await system.control.addRunner(named: MachineName("PC")!)
      try await system.withRunner(token) { () async throws in
        let job = try await system.submit(coordinator, client)
        try await system.waitUntilStarted()
        _ = try await CoordinatorConnection.withConnection(to: coordinator) {
          try await $0.cancel(job, token: client)
        }
        try system.fake.write("go", "")
        let ending = try await system.ending(of: job, coordinator, client)
        #expect(ending.conclusion == JobConclusion(.cancelled))
        #expect(!system.fake.calls.contains("install"))
      }
    }
  }

  @Test("If the runner is stopped, it cleans up and says so")
  func shutdown() async throws {
    try system.fake.before("runxctest", "echo > \"$S/started\"; exec sleep 60")
    try await system.withCoordinator { _ in
      let (coordinator, client) = try await system.pair()
      let token = try await system.control.addRunner(named: MachineName("PC")!)
      let job = try await system.withRunner(token) { () async throws -> JobID in
        let job = try await system.submit(coordinator, client)
        try await system.waitUntilStarted()
        return job
      }
      let ending = try await system.ending(of: job, coordinator, client)
      #expect(
        ending.conclusion == JobConclusion(.infrastructureError, reason: "The runner was stopped"))
      #expect(!ending.isAbandoned)
      try system.expectClean()
    }
  }

  @Test("A job goes on while the coordinator restarts")
  func coordinatorRestart() async throws {
    try system.fake.before(
      "runxctest", "echo > \"$S/started\"; while [ ! -f \"$S/go\" ]; do sleep 0.05; done")
    let token = try await system.withCoordinator { _ in
      try await system.control.addRunner(named: MachineName("PC")!)
    }
    // The results arrive before the runner has announced itself to the new coordinator.
    let slowGreeting: (inout Runner.Configuration) -> Void = {
      $0.pause = .seconds(2)
      $0.reportPause = .milliseconds(20)
    }
    // The coordinator and its port change in between, so the runner spans both.
    try await system.withRunner(token, slowGreeting) { () async throws in
      let (paired, client, job) = try await system.withCoordinator { _ in
        let (coordinator, client) = try await system.pair()
        let job = try await system.submit(coordinator, client)
        try await system.waitUntilStarted()
        return (coordinator, client, job)
      }
      try system.fake.write("go", "")
      try await Task.sleep(for: .milliseconds(500))
      try await system.withCoordinator { port in
        let coordinator = PairedCoordinator(
          address: paired.address, port: port, certificate: paired.certificate)
        let ending = try await system.ending(of: job, coordinator, client)
        #expect(ending.conclusion == JobConclusion(.passed))
        #expect(!ending.isAbandoned)
        #expect(try await system.results(of: job, coordinator, client).0 != nil)
      }
    }
    try system.expectClean()
    #expect(system.fake.calls.count { $0 == "runxctest" } == 1)
  }

  @Test("A second process with the same token takes over, and the first one cleans up and ends")
  func takeover() async throws {
    try system.fake.before("runxctest", "echo > \"$S/started\"; exec sleep 60")
    try await system.withCoordinator { _ in
      let (coordinator, client) = try await system.pair()
      let token = try await system.control.addRunner(named: MachineName("PC")!)
      let first = try system.runner(token)
      let task = Task { try await first.run() }
      let job = try await system.submit(coordinator, client)
      try await system.waitUntilStarted()
      let second = RunnerConnection(
        directory: system.root.appending(path: "runners"), token: token)
      try await second.begin()
      await #expect(throws: Runner.Failure.replaced) { try await task.value }
      #expect(try await system.ending(of: job, coordinator, client).isAbandoned)
      try system.expectClean()
    }
  }

  @Test(
    "A job waits until the iPhone is ready",
    arguments: [
      (
        "info",
        "echo '{\"ProductType\":\"a\",\"ProductVersion\":\"18\",\"PasswordProtected\":true}'"
      ),
      ("image", "echo '{\"level\":\"INFO\",\"msg\":\"none\"}' >&2"),
      ("list", "echo '{\"deviceList\":[]}'"), ("info", "fail 'no answer'"),
    ])
  func waiting(command: String, script: String) async throws {
    let fake = system.fake
    try fake.before(
      command, "if [ ! -f \"$S/ready\" ]; then echo > \"$S/started\"; \(script); exit; fi")
    try await system.withCoordinator { _ in
      let (coordinator, client) = try await system.pair()
      let token = try await system.control.addRunner(named: MachineName("PC")!)
      let job = try await system.submit(coordinator, client)
      try await system.withRunner(token) { () async throws in
        try await system.waitUntilStarted()
        try await Task.sleep(for: .milliseconds(500))
        let status = try await CoordinatorConnection.withConnection(to: coordinator) {
          try await $0.job(job, token: client)
        }
        #expect(status.job.state == .queued)
      }
      try fake.write("ready", "")
      try await system.withRunner(token) { () async throws in
        #expect(
          try await system.ending(of: job, coordinator, client).conclusion.outcome == .passed)
      }
    }
  }

  @Test("What an earlier process left on the iPhone is removed before the next job")
  func recovery() async throws {
    try system.fake.write("installed", "com.example.Other Other\ncom.example.App App\n")
    try system.leases.take(
      .init(
        bundles: [BundleIdentifier(FakeGoIOS.app)!],
        paths: ["/var/containers/com.example.App"], isInstalled: true), of: FakeGoIOS.udid)
    // The first attempt fails.
    try system.fake.before(
      "uninstall", "if [ ! -f \"$S/started\" ]; then echo > \"$S/started\"; fail 'busy'; fi")
    try await system.withCoordinator { _ in
      let (coordinator, client) = try await system.pair()
      let token = try await system.control.addRunner(named: MachineName("PC")!)
      try await system.withRunner(token) { () async throws in
        let job = try await system.submit(coordinator, client)
        #expect(
          try await system.ending(of: job, coordinator, client).conclusion.outcome == .passed)
      }
      try system.expectClean()
    }
  }

  @Test("A runner with a wrong token ends at once")
  func wrongToken() async throws {
    try await system.withCoordinator { _ async throws in
      let runner = try system.runner(Secret())
      await #expect(throws: Runner.Failure.refused(.unauthorized)) { try await runner.run() }
    }
  }

  @Test("Without the coordinator, the iPhone is cleaned up at once, and the runner can end")
  func endWithoutCoordinator() async throws {
    try system.fake.before(
      "runxctest", "echo > \"$S/started\"; while [ ! -f \"$S/go\" ]; do sleep 0.05; done")
    let token = try await system.withCoordinator { _ in
      try await system.control.addRunner(named: MachineName("PC")!)
    }
    // Ends within the time limit of the test only if the runner does not wait for ten minutes.
    try await system.withRunner(token) { () async throws in
      try await system.withCoordinator { _ in
        let (coordinator, client) = try await system.pair()
        _ = try await system.submit(coordinator, client)
        try await system.waitUntilStarted()
      }
      try system.fake.write("go", "")
      while try system.leases.lease(of: FakeGoIOS.udid) != nil {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(system.fake.installed == ["com.example.Other Other"])
      // The report is under way when the runner is told to end.
      try await Task.sleep(for: .milliseconds(300))
    }
    try system.expectClean()
  }

  @Test("The files of a job do not count for the commands that look for iPhones")
  func ownDirectory() async throws {
    try system.fake.before("list", "echo \"$TMPDIR\" >> \"$S/directories\"")
    try await system.withCoordinator { _ in
      let token = try await system.control.addRunner(named: MachineName("PC")!)
      try await system.withRunner(token) { () async throws in
        while system.fake.read("directories").isEmpty {
          try await Task.sleep(for: .milliseconds(20))
        }
      }
    }
    let directories = system.fake.read("directories").split(separator: "\n")
    #expect(directories.allSatisfy { $0.hasSuffix("/devices") || $0.hasSuffix("/devices/") })
  }

  @Test("The beginning of a shortened output is no rest of an identifier")
  func logBorder() throws {
    let url = system.fake.root.appending(path: "border.log")
    let udid = FakeGoIOS.udid
    // Without a line break, and with other identifiers that get shorter.
    let end = String(repeating: "x", count: 100_000) + String(repeating: "\(udid) ", count: 6)
    try Data("XX\(udid) \(end)".utf8).write(to: url)
    for cut in 0...udid.utf8.count + 2 {
      let log = try #require(
        try TestLog.end(of: url, hiding: udid, maximumBytes: end.utf8.count + cut))
      let text = String(decoding: log, as: UTF8.self).split(separator: "\n")[1]
      #expect(text.drop { $0 != "x" }.count > 99_000)
      #expect(!text.prefix(40).contains(udid.suffix(6)))
    }
  }

  @Test("No field of a report contains an identifier, and long names do not make it too large")
  func reportFields() throws {
    let udid = FakeGoIOS.udid
    let report = TestReport(
      cases: (0..<2000).map {
        .init(
          className: udid, methodName: "\(udid)\($0)", status: $0 == 0 ? .unknown(udid) : .failed,
          seconds: 1, failure: .init(message: "m", file: String(repeating: "f", count: 4000)))
      }
    ).prepared(hiding: udid)
    let data = try APICoding.encode(report)
    #expect(data.count <= ResultLimits.reportBytes)
    #expect(!String(decoding: data, as: UTF8.self).contains(udid))
  }

  @Test("If a report has too many cases, those with a problem stay")
  func manyCases() throws {
    var report = TestReport(
      cases: (0..<60_000).map {
        .init(className: "Tests", methodName: "test\($0)", status: .passed, seconds: 1)
      })
    report.cases[59_999].status = .failed
    report.cases[59_999].failure = .init(message: "expected 1, got 2")
    let prepared = report.prepared(hiding: FakeGoIOS.udid)
    #expect(try APICoding.encode(prepared).count <= ResultLimits.reportBytes)
    #expect(prepared.cases.last == report.cases.last)
    #expect(prepared.cases.first == report.cases.first)
    #expect(try prepared.cases.count + #require(prepared.omittedCases) == 60_000)
    // Not many more than necessary.
    #expect(try APICoding.encode(prepared).count > ResultLimits.reportBytes - 1000)
    #expect(TestReport(cases: []).prepared(hiding: "a").omittedCases == nil)
  }

  @Test("An identifier is hidden whatever the case of its letters is")
  func mixedCase() {
    #expect("x 0a-Bc 0AbC 0a-b".hidingIdentifier("0A-BC") == "x <iPhone> <iPhone> 0a-b")
    #expect("0A-BC".hidingIdentifier("") == "0A-BC")
    #expect("0A-bc\u{301}".hidingIdentifier("0A-BC") == "<iPhone>\u{301}")
  }

  @Test("A long output is shortened, and contains no identifier")
  func log() throws {
    let url = system.fake.root.appending(path: "long.log")
    #expect(try TestLog.end(of: url, hiding: FakeGoIOS.udid) == nil)
    let lines = (0..<1000).map { "line \($0) \(FakeGoIOS.udid) \(FakeGoIOS.udid.lowercased())\n" }
    try Data(lines.joined().utf8).write(to: url)
    let whole = try #require(try TestLog.end(of: url, hiding: FakeGoIOS.udid))
    #expect(whole == Data((0..<1000).map { "line \($0) <iPhone> <iPhone>\n" }.joined().utf8))
    for size in 990...1010 {
      let end = try #require(
        try TestLog.end(of: url, hiding: FakeGoIOS.udid, maximumBytes: size))
      #expect(end.count <= size)
      let text = String(decoding: end, as: UTF8.self).split(separator: "\n")
      #expect(text[0].hasPrefix("[The beginning"))
      #expect(text[1].hasPrefix("line ") && text[1].hasSuffix(" <iPhone> <iPhone>"))
      #expect(text.last == "line 999 <iPhone> <iPhone>")
    }
  }

  @Test("A report is shortened if it is too large, and contains no identifier")
  func report() throws {
    let failure = TestReport.Failure(
      message: "\(FakeGoIOS.udid) " + String(repeating: "x", count: 9000), file: FakeGoIOS.udid)
    let report = TestReport(
      cases: (0..<1000).map {
        .init(
          className: "Tests", methodName: "test\($0)", status: .failed, seconds: 1,
          failure: failure)
      }
    ).prepared(hiding: FakeGoIOS.udid)
    let data = try APICoding.encode(report)
    #expect(data.count <= ResultLimits.reportBytes)
    #expect(!String(decoding: data, as: UTF8.self).contains(FakeGoIOS.udid))
    #expect(report.cases.count == 1000)
    #expect(report.cases[0].failure?.message.hasPrefix("<iPhone> xxx") == true)
  }
}
