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
  var pause = Duration.seconds(1)

  private let stopReason = NIOLockedValueBox<StopReason?>(nil)

  init(
    assignment: RunnerInstructions.Assignment, connection: RunnerConnection, program: URL,
    udid: String, agentPort: UInt16, leases: DeviceLeases, directory: URL, logger: Logger
  ) {
    self.assignment = assignment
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
    stopReason.withLockedValue { $0 = $0 ?? reason }
  }

  /// Returns why the iPhone cannot take another job, or `nil`.
  func run() async -> String? {
    var result: DeviceTestRun.Result?
    do {
      try createDirectories()
      result = try await execute()
    } catch {
      // Nothing has changed on the iPhone.
      await conclude(DeviceTestRun.conclusion(for: Task.isCancelled ? CancellationError() : error))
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
    let preparation = Duration.seconds(assignment.limits.preparation)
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
      var limits = assignment.limits
      limits.preparation -= Int((ContinuousClock.now - start).components.seconds)
      return await DeviceTestRun(
        goIOS: goIOS, artifact: artifactURL, manifest: manifest, directory: runURL,
        leases: leases, limits: limits
      ).run(confirmStart: mayStart, onConclusion: conclude)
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
      try await untilAnswered {
        do { try await connection.download(file, of: attempt, to: url) } catch {
          // A part of it may be there.
          try? FileManager.default.removeItem(at: url)
          throw error
        }
      }
    }
    return manifest
  }

  /// Nobody may assume that the answer is yes. The job could run twice.
  private func mayStart() async throws -> Bool {
    try await untilAnswered { try await connection.mayStart(attempt) }
  }

  // MARK: Reports

  private func conclude(_ conclusion: JobConclusion) async {
    var conclusion = conclusion
    if conclusion.outcome == .cancelled {
      switch stopReason.withLockedValue({ $0 }) {
      case .cancelled: break
      // The coordinator has decided already, or another process has taken over.
      case .abandoned: return
      case .shutdown, nil:
        conclusion = JobConclusion(.infrastructureError, reason: "The runner was stopped")
      }
    }
    logger.info(
      "A job ended",
      metadata: ["job": "\(attempt.job)", "outcome": "\(conclusion.outcome.rawValue)"])
    await Task { [conclusion] in
      await deliver("conclusion") { try await connection.conclude(attempt, conclusion) }
    }.value
  }

  private func report(_ result: DeviceTestRun.Result?) async {
    if let report = result?.report, !report.isEmpty {
      let report = report.prepared(hiding: udid)
      await deliver("report") { try await connection.send(report, of: attempt) }
    }
    do {
      if let log = try TestLog.end(of: runURL.appending(path: "tests.log"), hiding: udid) {
        await deliver("log") { try await connection.send(log: log, of: attempt) }
      }
    } catch {
      logger.error("The output of the tests could not be read", metadata: ["error": "\(error)"])
    }
    await deliver("end") { try await connection.end(attempt) }
  }

  /// Tries again while the coordinator is away. Gives up if it does not want the report.
  private func deliver(
    _ name: String, _ request: @escaping @Sendable () async throws -> Void
  ) async {
    do {
      // At the end of this process, there is not much time.
      let isEnding = stopReason.withLockedValue { $0 } == .shutdown
      let patience = isEnding ? min(patience, .seconds(15)) : patience
      let result: Void? = try await withTimeout(patience) { try await untilAnswered(request) }
      if result == nil { throw RunnerConnection.Failure.unreachable("Gave up") }
    } catch {
      logger.warning(
        "The coordinator did not accept a report",
        metadata: ["job": "\(attempt.job)", "report": "\(name)", "error": "\(error)"])
    }
  }

  private func untilAnswered<Answer: Sendable>(
    _ request: @Sendable () async throws -> Answer
  ) async throws -> Answer {
    while true {
      do { return try await request() } catch let failure as RunnerConnection.Failure
        where failure.isTemporary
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
      guard let failure = report.cases[index].failure else { continue }
      report.cases[index].failure?.message = failure.message.hidingIdentifier(udid)
      report.cases[index].failure?.file = failure.file?.hidingIdentifier(udid)
    }
    for length in [1000, 100, 0] {
      if let data = try? APICoding.encode(report), data.count <= ResultLimits.reportBytes { break }
      for index in report.cases.indices {
        report.cases[index].failure?.message.shorten(to: length)
      }
    }
    return report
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
    // A few bytes more than are sent, so that no part of the identifier stays at the border.
    let notice = Data("[The beginning of the output is missing, because it is too long.]\n".utf8)
    guard size > maximumBytes else {
      try file.seek(toOffset: 0)
      return (try file.readToEnd() ?? Data()).hidingIdentifier(udid)
    }
    try file.seek(toOffset: size - UInt64(maximumBytes))
    let data = (try file.readToEnd() ?? Data()).hidingIdentifier(udid)
    // Begins with a complete line, if there is one.
    let end = data.suffix(maximumBytes - notice.count)
    let start = end.prefix(1 << 16).firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 }
    return notice + end[(start ?? end.startIndex)...]
  }
}
