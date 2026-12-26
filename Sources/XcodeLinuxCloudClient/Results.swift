import Foundation
import NIOFoundationCompat
import NIOHTTP1
import XcodeLinuxCloudCore

extension CoordinatorConnection {
  /// The results of the tests. `nil` if there are none, for example because the job was cancelled.
  public func report(of job: JobID, token: Secret) async throws -> TestReport? {
    let response = try await execute(.GET, "v1/jobs/\(job)/report", token: token, body: nil)
    guard response.status == .ok else {
      let error = try await error(response)
      if error.code == .noResults { return nil }
      throw ClientFailure.refused(error)
    }
    return try await answer(TestReport.self, of: response)
  }

  /// What the tests printed. `nil` if no test started. It can contain anything.
  public func log(of job: JobID, token: Secret) async throws -> Data? {
    let response = try await execute(.GET, "v1/jobs/\(job)/log", token: token, body: nil)
    guard response.status == .ok else {
      let error = try await error(response)
      if error.code == .noResults { return nil }
      throw ClientFailure.refused(error)
    }
    return try await collect(response)
  }

  /// Waits until the job has ended, also while the coordinator is away for some minutes.
  ///
  /// - Parameters:
  ///   - patience: How long to wait for a coordinator that does not answer.
  ///   - onChange: Hears about every new state, and about problems with the connection.
  public func waitForEnd(
    of job: JobID, token: Secret, patience: Duration = .seconds(5 * 60),
    pause: Duration = .seconds(1), onChange: @Sendable (Progress) -> Void
  ) async throws -> JobStatus {
    var last: Progress?
    // The time that this machine sleeps does not count.
    var lastAnswer = SuspendingClock.now
    while true {
      let progress: Progress
      do {
        let status = try await self.job(job, token: token)
        lastAnswer = .now
        if case .finished = status.job.state { return status }
        progress = .phase(JobSummary(status).phase)
      } catch let failure as ClientFailure where failure.isUnavailable {
        guard SuspendingClock.now - lastAnswer < patience else { throw failure }
        progress = .noAnswer
      }
      if progress != last { onChange(progress) }
      last = progress
      try await Task.sleep(for: pause)
    }
  }

  public enum Progress: Hashable, Sendable {
    case phase(JobSummary.Phase)
    case noAnswer
  }
}
