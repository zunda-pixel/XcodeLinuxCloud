import Foundation
import Logging
import NIOConcurrencyHelpers
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// Everything that happens for one attempt of a job, from the download to the last report.
struct JobExecution: Sendable {
  enum StopReason: Sendable {
    /// The user cancelled the job.
    case cancelled
    /// The coordinator no longer waits for the job.
    case abandoned
    /// This process ends.
    case shutdown
  }

  let assignment: RunnerInstructions.Assignment
  private let limits: TimeLimits
  let connection: RunnerConnection
  let program: URL
  let udid: String
  let agentPort: UInt16
  let leases: DeviceLeases
  /// A directory for this attempt. It does not exist yet, and is deleted in the end.
  let directory: URL
  let logger: Logger
  /// How long to try again if the coordinator does not answer.
  var patience = Duration.seconds(10 * 60)
  /// How long to try if this process has to end.
  var patienceAtEnd = Duration.seconds(15)
  var pause = Duration.seconds(1)
  var settlingTime = Duration.seconds(10)

  private struct State {
    var stopReason: StopReason?
    /// When this process was told to end. That can also happen after another reason to stop.
    var shutdown: ContinuousClock.Instant?
    /// The delivery of the conclusion, which goes on while the iPhone is cleaned up.
    var conclusion: Task<Void, Never>?
  }

  private let state = NIOLockedValueBox(State())

  init(
    assignment: RunnerInstructions.Assignment, connection: RunnerConnection, program: URL,
    udid: String, agentPort: UInt16, leases: DeviceLeases, directory: URL, logger: Logger
  ) {
    self.assignment = assignment
    limits = assignment.limits.withinMaximum
    self.connection = connection
    self.program = program
    self.udid = udid
    self.agentPort = agentPort
    self.leases = leases
    self.directory = directory
    self.logger = logger
  }

  private var attempt: AttemptReference { assignment.attempt }

  /// Remember why, and cancel the task that runs ``run()`` afterwards.
  func stop(_ reason: StopReason) {
    state.withLockedValue {
      $0.stopReason = $0.stopReason ?? reason
      if reason == .shutdown { $0.shutdown = $0.shutdown ?? .now }
    }
  }

  /// Returns why the iPhone cannot take another job, or `nil`.
  func run() async -> String? {
    var result: DeviceTestRun.Result?
    do {
      try createDirectories()
      result = try await execute()
    } catch {
      // Nothing has changed on the iPhone.
      conclude(DeviceTestRun.conclusion(for: Task.isCancelled ? CancellationError() : error))
    }
    // The job may be cancelled, but its reports still have to arrive.
    await Task { [result] in await report(result) }.value
    do { try FileManager.default.removeItem(at: directory) } catch {
      logger.error("The files of a job could not be deleted", metadata: ["error": "\(error)"])
    }
    return result?.deviceProblem
  }

  // MARK: Execution

  private var artifactURL: URL { directory.appending(path: "artifact") }
  private var runURL: URL { directory.appending(path: "run") }

  private func createDirectories() throws {
    for name in ["", "artifact", "work", "agent", "run"] {
      try FileManager.default.createDirectory(
        at: name.isEmpty ? directory : directory.appending(path: name),
        withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
  }

  private func execute() async throws -> DeviceTestRun.Result {
    let start = ContinuousClock.now
    let preparation = Duration.seconds(limits.preparation)
    guard let manifest = try await withTimeout(preparation, { try await download() }) else {
      throw GoIOS.Problem.timedOut
    }
    let agent = TunnelAgent(
      executable: program, udid: udid, directory: directory.appending(path: "agent"),
      port: agentPort)
    let goIOS = GoIOS(
      executable: program, udid: udid, directory: directory.appending(path: "work"),
      agentPort: agentPort)
    return try await agent.withTunnel {
      var limits = limits
      limits.preparation -= Int((ContinuousClock.now - start).components.seconds)
      var run = DeviceTestRun(
        goIOS: goIOS, artifact: artifactURL, manifest: manifest, directory: runURL,
        leases: leases, limits: limits)
      run.settlingTime = settlingTime
      return await run.run(confirmStart: mayStart, onConclusion: { conclude($0) })
    }
  }

  private func download() async throws -> ArtifactManifest {
    guard case .iOSDeviceTests(let id, _) = assignment.work else {
      throw GoIOS.Problem.failed("This runner cannot do this kind of work")
    }
    let manifest = try await untilAnswered { try await connection.manifest(attempt, id: id) }
    for file in manifest.files {
      let url = artifactURL.appending(path: file.path.string, directoryHint: .notDirectory)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try await untilAnswered { try await connection.download(file, of: attempt, to: url) }
    }
    return manifest
  }

  /// Nobody may assume that the answer is yes. The job could run twice.
  private func mayStart() async throws -> Bool {
    let mayStart = try await untilAnswered { try await connection.mayStart(attempt) }
    // The only reason for a no. The next instructions would say the same.
    if !mayStart { stop(.cancelled) }
    return mayStart
  }

  // MARK: Reports

  /// Does not wait for the answer. The apps must not stay on the iPhone while the coordinator is away.
  private func conclude(_ conclusion: JobConclusion) {
    var conclusion = conclusion
    if conclusion.outcome == .cancelled {
      switch state.withLockedValue({ $0.stopReason }) {
      case .cancelled: break
      // The coordinator has decided already, or another process has taken over.
      case .abandoned: return
      case .shutdown, nil:
        conclusion = JobConclusion(.infrastructureError, reason: "The runner was stopped")
      }
    }
    // A path can contain the name of the user of this PC.
    conclusion = JobConclusion(
      conclusion.outcome,
      reason: conclusion.reason?.hidingIdentifier(udid)
        .replacing(directory.path(percentEncoded: false), with: "<job>")
        .replacing(NSHomeDirectory() + "/", with: "~/"))
    logger.info(
      "A job ended",
      metadata: ["job": "\(attempt.job)", "outcome": "\(conclusion.outcome.rawValue)"])
    let delivery = Task { [conclusion] in
      await deliver("conclusion", since: .now) {
        try await connection.conclude(attempt, conclusion)
      }
    }
    state.withLockedValue { $0.conclusion = delivery }
  }

  private func report(_ result: DeviceTestRun.Result?) async {
    let start = ContinuousClock.now
    await state.withLockedValue { $0.conclusion }?.value
    if let report = result?.report, !report.isEmpty {
      let report = report.prepared(hiding: udid)
      await deliver("report", since: start) { try await connection.send(report, of: attempt) }
    }
    do {
      if let log = try TestLog.end(of: runURL.appending(path: "tests.log"), hiding: udid) {
        await deliver("log", since: start) { try await connection.send(log: log, of: attempt) }
      }
    } catch {
      logger.error("The output of the tests could not be read", metadata: ["error": "\(error)"])
    }
    await deliver("end", since: start) { try await connection.end(attempt) }
  }

  /// Tries again while the coordinator is away. Gives up if it does not want the report.
  ///
  /// - Parameter start: When the first of several reports began. Together, they get only a short time
  ///   if this process has to end.
  private func deliver(
    _ name: String, since start: ContinuousClock.Instant,
    _ request: @escaping @Sendable () async throws -> Void
  ) async {
    let latest = ContinuousClock.now + patience
    do {
      let isDelivered = try await withThrowingTaskGroup(of: Bool.self) { group in
        group.addTask {
          try await untilAnswered(request)
          return true
        }
        group.addTask {
          // Looks again and again, because the end of the process can come at any time.
          while true {
            let shutdown = state.withLockedValue { $0.shutdown }
            let end = shutdown.map { min(latest, max($0, start) + patienceAtEnd) } ?? latest
            guard ContinuousClock.now < end else { return false }
            try await Task.sleep(for: .milliseconds(200))
          }
        }
        defer { group.cancelAll() }
        return try await group.next() ?? false
      }
      if !isDelivered { throw RunnerConnection.Failure.unreachable("Gave up") }
    } catch {
      logger.warning(
        "The coordinator did not accept a report",
        metadata: ["job": "\(attempt.job)", "report": "\(name)", "error": "\(error)"])
    }
  }

  /// Tries again while the coordinator is away or has just started. ``Runner`` announces this process.
  private func untilAnswered<Answer: Sendable>(
    _ request: @Sendable () async throws -> Answer
  ) async throws -> Answer {
    while true {
      do { return try await request() } catch let failure as RunnerConnection.Failure
        where failure.isTemporary || failure.isBeforeGreeting
      { try await Task.sleep(for: pause) }
    }
  }
}

extension TestReport {
  fileprivate var isEmpty: Bool { cases.isEmpty && failuresOutsideTests == 0 }

  /// Without the identifier of the iPhone, and small enough for the coordinator.
  func prepared(hiding udid: String) -> TestReport {
    var report = self
    for index in report.cases.indices {
      report.cases[index].className = report.cases[index].className.hidingIdentifier(udid)
      report.cases[index].methodName = report.cases[index].methodName.hidingIdentifier(udid)
      if case .unknown(let text) = report.cases[index].status {
        report.cases[index].status = .unknown(text.hidingIdentifier(udid))
      }
      guard let failure = report.cases[index].failure else { continue }
      report.cases[index].failure?.message = failure.message.hidingIdentifier(udid)
      report.cases[index].failure?.file = failure.file?.hidingIdentifier(udid)
    }
    for length in [1000, 100, 0] {
      if let data = try? APICoding.encode(report), data.count <= ResultLimits.reportBytes { break }
      for index in report.cases.indices {
        report.cases[index].failure?.message.shorten(to: length)
        report.cases[index].failure?.file?.shorten(to: max(length, 100))
        report.cases[index].className.shorten(to: max(length, 100))
        report.cases[index].methodName.shorten(to: max(length, 100))
      }
    }
    report.omitCases(from: ResultLimits.reportBytes)
    return report
  }
}

extension TestReport {
  /// Leaves out as many cases as necessary. Those without a problem go first, and the last ones before
  /// the first ones.
  private mutating func omitCases(from maximumBytes: Int) {
    func size(_ value: some Encodable) -> Int { (try? APICoding.encode(value).count) ?? 0 }
    // The number of omitted cases needs some space too.
    var excess = size(self) + 100 - maximumBytes
    guard excess > 100 else { return }
    var omitted: Set<Int> = []
    let isHarmless = cases.map { [.passed, .skipped, .expectedFailure].contains($0.status) }
    let order =
      cases.indices.reversed().filter { isHarmless[$0] }
      + cases.indices.reversed().filter { !isHarmless[$0] }
    for index in order where excess > 0 {
      omitted.insert(index)
      // With the comma.
      excess -= size(cases[index]) + 1
    }
    cases = cases.indices.filter { !omitted.contains($0) }.map { cases[$0] }
    omittedCases = omitted.count
  }
}

extension String {
  fileprivate mutating func shorten(to length: Int) { self = bounded(to: length) }
}

/// What the tests printed, as it leaves this PC.
enum TestLog {
  /// Returns `nil` if no test started.
  static func end(
    of url: URL, hiding udid: String, maximumBytes: Int = ResultLimits.logBytes
  ) throws -> Data? {
    let path = url.path(percentEncoded: false)
    guard try FileDescriptor.exists(path) else { return nil }
    let file = try FileDescriptor.openForReading(path).takeHandle()
    let size = try file.seekToEnd()
    let notice = Data("[The beginning of the output is missing, because it is too long.]\n".utf8)
    guard size > maximumBytes else {
      try file.seek(toOffset: 0)
      return (try file.readToEnd() ?? Data()).hidingIdentifier(udid)
    }
    // The first bytes can be the rest of an identifier, which nobody would recognize.
    let offset = size - UInt64(maximumBytes)
    let extra = min(offset, UInt64(udid.utf8.count))
    try file.seek(toOffset: offset - extra)
    let data = (try file.readToEnd() ?? Data()).hidingIdentifier(udid).dropFirst(Int(extra))
    // Begins with a complete line, if there is one.
    let end = data.suffix(maximumBytes - notice.count)
    let start = end.prefix(1 << 16).firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 }
    return notice + end[(start ?? end.startIndex)...]
  }
}
