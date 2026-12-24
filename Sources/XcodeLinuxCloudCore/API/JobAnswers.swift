import Foundation

/// A job as its client sees it.
public struct JobStatus: Hashable, Sendable, Codable {
  public var job: Job
  public var submittedAt: Date
  public var finishedAt: Date?

  public init(job: Job, submittedAt: Date, finishedAt: Date?) {
    self.job = job
    self.submittedAt = submittedAt
    self.finishedAt = finishedAt
  }
}

/// The answer to the request to cancel a job.
public struct JobCancellation: Hashable, Sendable, Codable {
  public var decision: Job.CancellationDecision

  public init(decision: Job.CancellationDecision) {
    self.decision = decision
  }
}
