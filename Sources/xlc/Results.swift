import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudCore

struct Results: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Shows the results of the tests of a job.",
    discussion: """
      The exit code tells whether the question was answered, not how the job ended. Use "xlc wait" \
      for that.
      """)

  @Argument(help: "The ID of the job.")
  var id: JobID
  @Flag(help: "Prints JSON for other programs.")
  var json = false

  func run() async throws {
    let id = id
    let result = try await withCoordinator { try await JobResult(id, $0, token: $1) }
    guard case .finished = result.job.job.state else {
      throw UsageError("The job has not ended yet. Use \"xlc wait\" to wait for it.")
    }
    try result.show(json: json)
  }
}

struct Log: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Prints what the tests of a job have printed.",
    discussion: """
      Characters that could change what a terminal shows are left out, and very long lines are \
      shortened.
      """)

  @Argument(help: "The ID of the job.")
  var id: JobID
  @Flag(help: "Prints the original, which can control a terminal. Write it to a file.")
  var raw = false

  func run() async throws {
    let id = id
    guard let log = try await withCoordinator({ try await $0.log(of: id, token: $1) }) else {
      return warn("There is no output. The job has not ended, or no test has started.")
    }
    if raw { return show(log) }
    for line in String(decoding: log, as: UTF8.self).split(
      omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    { show(String(line).neutralizedForTerminal) }
  }
}

struct Wait: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Waits until a job has ended, and shows its results.",
    discussion: """
      \(exitCodes) Ctrl-C ends only this command, and the job goes on.
      """)

  static let exitCodes = """
    The exit code is 0 if the tests passed, 1 only if a test failed, 69 if something else went wrong, \
    124 after a time limit, and 130 if the job was cancelled.
    """

  @Argument(help: "The ID of the job.")
  var id: JobID
  @Flag(help: "Prints JSON for other programs.")
  var json = false

  func run() async throws {
    let id = id
    try await withCoordinator { connection, token in
      _ = try await connection.waitForEnd(of: id, token: token, onChange: showProgress)
      return try await JobResult(id, connection, token: token)
    }.end(json: json)
  }
}

/// Submits a job and waits for its end. From the submission on, Ctrl-C cancels the job.
func follow(
  _ connection: CoordinatorConnection, token: Secret,
  submission: @escaping @Sendable () async throws -> JobStatus
) async throws -> JobResult {
  let (signals, signal) = AsyncStream<Void>.makeStream()
  return try await withSignals([SIGINT, SIGTERM]) {
    signal.yield()
  } during: {
    let submission = Task { try await submission().job.id }
    let cancellation = Task {
      var isCancelling = false
      for await _ in signals {
        guard !isCancelling else {
          warn("The job may still be running. Check with \"xlc jobs\".")
          exit(CommandStatus.cancelled)
        }
        isCancelling = true
        warn("Cancelling the job. Press Ctrl-C again to stop waiting for the end.")
        // In a task of its own, so that the next Ctrl-C works while the coordinator does not answer.
        Task {
          guard let id = try? await submission.value else { return }
          await cancelJob(id, connection, token: token)
        }
      }
    }
    defer { cancellation.cancel() }
    let id = try await submission.value
    warn("Submitted the job \(id).")
    _ = try await connection.waitForEnd(of: id, token: token, onChange: showProgress)
    return try await JobResult(id, connection, token: token)
  }
}

/// Tries again while the coordinator is away. Otherwise the user would believe that the job stops.
private func cancelJob(
  _ id: JobID, _ connection: CoordinatorConnection, token: Secret
) async {
  var isFirst = true
  while true {
    do {
      _ = try await connection.cancel(id, token: token)
      return
    } catch let failure as ClientFailure where failure.isUnavailable {
      if isFirst { warn("The job is not cancelled yet, because the coordinator does not answer.") }
      isFirst = false
      try? await Task.sleep(for: .seconds(1))
    } catch { return warn("The job could not be cancelled: \(error)") }
  }
}

@Sendable
private func showProgress(_ progress: CoordinatorConnection.Progress) {
  switch progress {
  case .phase(.queued): warn("Waiting for a free iPhone ...")
  case .phase(.assigned): warn("Preparing ...")
  case .phase(.running): warn("Running on the iPhone ...")
  case .phase(.finished): break
  case .noAnswer: warn("The coordinator does not answer. Trying again ...")
  }
}

/// A job and its results, also as JSON.
struct JobResult: Encodable, Sendable {
  let job: JobStatus
  /// Missing if no test has a result.
  let report: TestReport?

  init(_ id: JobID, _ connection: CoordinatorConnection, token: Secret) async throws {
    job = try await connection.job(id, token: token)
    report = try await connection.report(of: id, token: token)
  }

  private var ending: Job.Ending? {
    if case .finished(let ending) = job.job.state { ending } else { nil }
  }

  func show(json: Bool) throws {
    guard let ending else { return }
    if ending.mayStillBeRunning {
      warn("The runner was lost. The tests may still be running on the iPhone.")
    }
    if json { try showJSON(self) } else { showResults(report, ending.conclusion) }
  }

  /// Ends the command with the code of the outcome.
  func end(json: Bool) throws {
    try show(json: json)
    guard let ending else { return }
    let code = CommandStatus.code(for: ending.conclusion.outcome)
    if code != 0 { throw ExitCode(code) }
  }
}
