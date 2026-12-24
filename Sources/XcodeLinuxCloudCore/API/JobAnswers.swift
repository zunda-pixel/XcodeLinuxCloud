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

/// A job in the list of a client. It leaves out the request, which can be large.
public struct JobSummary: Hashable, Sendable, Codable {
  public enum Phase: String, Sendable, Codable {
    case queued, assigned, running, finished
  }

  public var id: JobID
  public var phase: Phase
  /// Set if the job is finished.
  public var outcome: JobOutcome?
  public var submittedAt: Date
  public var finishedAt: Date?

  public init(_ status: JobStatus) {
    id = status.job.id
    submittedAt = status.submittedAt
    finishedAt = status.finishedAt
    switch status.job.state {
    case .queued: phase = .queued
    case .assigned: phase = .assigned
    case .running: phase = .running
    case .finished(let ending):
      phase = .finished
      outcome = ending.conclusion.outcome
    }
  }
}

/// The answer to the request to cancel a job.
public struct JobCancellation: Hashable, Sendable, Codable {
  public var decision: Job.CancellationDecision

  public init(decision: Job.CancellationDecision) {
    self.decision = decision
  }
}
