import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudCore

struct Jobs: AsyncParsableCommand {
  static let configuration = CommandConfiguration(abstract: "Lists the jobs of this machine.")

  @Flag(help: "Prints JSON for other programs.")
  var json = false

  func run() async throws {
    let jobs = try await withCoordinator { try await $0.jobs(token: $1) }
    if json { return try showJSON(jobs) }
    if jobs.isEmpty { warn("There are no jobs.") }
    for job in jobs {
      let state = job.outcome?.rawValue ?? job.phase.rawValue
      show("\(job.id)  \(job.submittedAt.formatted(.iso8601))  \(state)")
    }
  }
}

struct Status: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Shows one job.",
    discussion: "The exit code tells whether the question was answered, not how the job ended.")

  @Argument(help: "The ID of the job.")
  var id: JobID
  @Flag(help: "Prints JSON for other programs.")
  var json = false

  func run() async throws {
    let id = id
    let status = try await withCoordinator { try await $0.job(id, token: $1) }
    if json { return try showJSON(status) }
    let summary = JobSummary(status)
    show("Job:        \(summary.id)")
    show("Submitted:  \(summary.submittedAt.formatted(.iso8601))")
    show("State:      \(summary.phase.rawValue)")
    if case .finished(let ending) = status.job.state {
      show("Outcome:    \(ending.conclusion.outcome.rawValue)")
      if let reason = ending.conclusion.reason {
        show("Reason:     \(reason.neutralizedForTerminal)")
      }
      if ending.mayStillBeRunning {
        show("The runner was lost. The tests may still be running on the iPhone.")
      }
    }
    if let date = summary.finishedAt { show("Finished:   \(date.formatted(.iso8601))") }
  }
}

struct Cancel: AsyncParsableCommand {
  static let configuration = CommandConfiguration(abstract: "Cancels a job.")

  @Argument(help: "The ID of the job.")
  var id: JobID

  func run() async throws {
    let id = id
    switch try await withCoordinator({ try await $0.cancel(id, token: $1) }) {
    case .cancelled: show("Cancelled.")
    case .requested: show("The runner will stop the job and clean up.")
    case .tooLate: show("The job had already ended.")
    }
  }
}

func showJSON(_ value: some Encodable, otherwise message: String? = nil) throws {
  // A runner or a test could have written parts of it.
  let text = String(decoding: try APICoding.encode(value), as: UTF8.self)
  show(text.jsonNeutralizedForTerminal, otherwise: message)
}

extension JobID: ExpressibleByArgument {
  public init?(argument: String) {
    guard let uuid = UUID(uuidString: argument) else { return nil }
    self.init(uuid)
  }
}
