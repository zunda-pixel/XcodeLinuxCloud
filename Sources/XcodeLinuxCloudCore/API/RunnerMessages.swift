import Foundation

/// One process of a runner. A new process has a new session, and none of the work of the old one.
public enum RunnerSession {}
public typealias RunnerSessionID = RandomID<RunnerSession>

/// One attempt to run a job.
public struct AttemptReference: Hashable, Sendable, Codable {
  public var job: JobID
  public var number: Int

  public init(job: JobID, number: Int) {
    self.job = job
    self.number = number
  }
}

/// How a runner announces its session.
public struct RunnerGreeting: Hashable, Sendable, Codable {
  /// What this process is still doing. That is nothing for a new one. After a restart of the
  /// coordinator, it keeps the runner from losing its work.
  public var active: [AttemptReference]

  public init(active: [AttemptReference]) {
    self.active = active
  }
}

/// What a runner says each time it asks for instructions (ADR-0009).
///
/// It asks again and again, also while it works. The coordinator then knows that it is alive.
public struct RunnerPoll: Hashable, Sendable, Codable {
  public var capabilities: RunnerCapabilities
  /// Every attempt that the runner has not finished yet.
  public var active: [ActiveAttempt]

  public struct ActiveAttempt: Hashable, Sendable, Codable {
    public var attempt: AttemptReference
    /// Whether the runner knows already that it should stop this one.
    public var isStopping: Bool

    public init(_ attempt: AttemptReference, isStopping: Bool) {
      self.attempt = attempt
      self.isStopping = isStopping
    }
  }

  public init(capabilities: RunnerCapabilities, active: [ActiveAttempt]) {
    self.capabilities = capabilities
    self.active = active
  }
}

/// The answer to a ``RunnerPoll``. It is empty if nothing happened for a while.
public struct RunnerInstructions: Hashable, Sendable, Codable {
  public var assignment: Assignment?
  /// The user cancelled these.
  public var cancelled: [AttemptReference]
  /// The coordinator gave these up. The runner stops them and cleans up.
  public var abandoned: [AttemptReference]

  public struct Assignment: Hashable, Sendable, Codable {
    public var attempt: AttemptReference
    public var placement: JobPlacement
    public var work: JobRequest.Work
    /// Already shortened by the wishes of the job.
    public var limits: TimeLimits

    public init(
      attempt: AttemptReference, placement: JobPlacement, work: JobRequest.Work, limits: TimeLimits
    ) {
      self.attempt = attempt
      self.placement = placement
      self.work = work
      self.limits = limits
    }
  }

  public init(
    assignment: Assignment? = nil, cancelled: [AttemptReference] = [],
    abandoned: [AttemptReference] = []
  ) {
    self.assignment = assignment
    self.cancelled = cancelled
    self.abandoned = abandoned
  }

  public var isEmpty: Bool { assignment == nil && cancelled.isEmpty && abandoned.isEmpty }
}

/// How much a runner may send about one job.
public enum ResultLimits {
  public static let reportBytes = 4 << 20
  public static let logBytes = 16 << 20
}

/// Whether the runner may change the device now.
public struct StartAnswer: Hashable, Sendable, Codable {
  public var mayStart: Bool

  public init(mayStart: Bool) {
    self.mayStart = mayStart
  }
}
