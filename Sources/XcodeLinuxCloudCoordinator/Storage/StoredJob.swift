import Foundation
import XcodeLinuxCloudCore

/// A job together with what only the coordinator needs to know about it.
///
/// A new property must be optional, or need a new ``formatVersion``.
public struct StoredJob: Hashable, Sendable, Codable, DirectoryRecord {
  static let formatVersion = 1

  public var id: JobID { job.id }
  public internal(set) var job: Job
  /// The client that submitted the job. No other client may learn that it exists.
  public let client: ClientID
  public let submittedAt: Date
  /// When the job went back to the queue. Its time with a runner does not count as waiting.
  public internal(set) var requeuedAt: Date?
  /// The attempts that ended with a return to the queue. Their runners may still work on them.
  public internal(set) var returnedAttempts: [Job.Attempt]?
  /// When the current attempt was assigned, to find runners that exceed their time limits.
  public internal(set) var assignedAt: Date?
  /// When the runner was allowed to start.
  public internal(set) var startedAt: Date?
  public internal(set) var finishedAt: Date?

  init(job: Job, client: ClientID, submittedAt: Date) {
    self.job = job
    self.client = client
    self.submittedAt = submittedAt
  }

  var isFinished: Bool {
    if case .finished = job.state { true } else { false }
  }

  var mayStillBeRunning: Bool {
    if case .finished(let outcome) = job.state { outcome.mayStillBeRunning } else { false }
  }

  /// The current attempt, or the last one.
  var attempt: Job.Attempt? {
    switch job.state {
    case .queued: nil
    case .assigned(let attempt), .running(let attempt): attempt
    case .finished(let ending): ending.attempt
    }
  }

  /// Whether the runner of the attempt may still send its results. After the coordinator has given it
  /// up, it has an hour.
  func acceptsResults(at date: Date) -> Bool {
    switch job.state {
    case .queued: false
    case .assigned, .running: true
    case .finished(let ending):
      ending.isAbandoned && ending.lateReport == nil
        && date.timeIntervalSince(finishedAt ?? .distantPast) < 60 * 60
    }
  }

  var artifact: ArtifactKey {
    switch job.request.work {
    case .iOSDeviceTests(let artifact, _): ArtifactKey(client: client, id: artifact)
    }
  }

  /// Notes the time of a change that was just made.
  mutating func recordChange(from old: Job.State, at date: Date) {
    guard job.state != old else { return }
    switch (old, job.state) {
    case (.queued, .assigned): (assignedAt, startedAt) = (date, nil)
    case (.queued, .running): (assignedAt, startedAt) = (date, date)
    case (.assigned, .running): startedAt = date
    case (.assigned(let attempt), .queued), (.running(let attempt), .queued):
      (requeuedAt, assignedAt, startedAt) = (date, nil, nil)
      returnedAttempts = (returnedAttempts ?? []) + [attempt]
    case (.finished, .finished): break
    case (_, .finished): finishedAt = date
    default: break
    }
  }
}

/// Names an artifact. The digest alone is not enough, because clients do not share artifacts.
public struct ArtifactKey: Hashable, Sendable {
  public let client: ClientID
  public let id: ContentDigest

  public init(client: ClientID, id: ContentDigest) {
    self.client = client
    self.id = id
  }
}
