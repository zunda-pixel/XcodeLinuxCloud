/// What a client asks for. It names typed parameters and never a command or a path.
public struct JobRequest: Hashable, Sendable, Codable {
  public var work: Work
  public var requirements: JobRequirements

  public enum Work: Hashable, Sendable, Codable {
    /// Runs the tests in an artifact of kind ``ArtifactManifest/Kind/iOSDeviceTests``.
    case iOSDeviceTests(artifact: SHA256Digest)
  }

  public init(work: Work, requirements: JobRequirements) {
    self.work = work
    self.requirements = requirements
  }
}

/// A job and the rules for how its state may change (ADR-0002).
///
/// The coordinator owns this value. It applies a change here first, stores the result, and only
/// then answers the caller.
public struct Job: Hashable, Sendable, Codable {
  public let id: JobID
  public let request: JobRequest
  public let maximumAttempts: Int
  public private(set) var state: State
  public private(set) var attemptCount: Int

  public enum State: Hashable, Sendable, Codable {
    case queued
    case assigned(Attempt)
    case running(Attempt)
    case finished(JobOutcome)
  }

  /// One assignment of the job to a runner.
  public struct Attempt: Hashable, Sendable, Codable {
    public let number: Int
    public let runner: RunnerID
    public internal(set) var isCancellationRequested = false
    /// Set before cleanup begins. Nothing that happens later changes it.
    public internal(set) var outcome: JobOutcome?
  }

  public enum StartDecision: Hashable, Sendable {
    /// The runner may change the device.
    case confirmed
    /// The runner must drop the job without touching the device.
    case refused
  }

  public enum TransitionError: Error, Hashable, Sendable {
    /// The job is not in a state that allows the change.
    case notAllowed
    /// The report belongs to an earlier attempt or comes from another runner.
    case staleAttempt
    /// The attempt already has a different outcome.
    case outcomeAlreadyDecided(JobOutcome)
  }

  /// - Precondition: `maximumAttempts` is positive.
  public init(id: JobID = JobID(), request: JobRequest, maximumAttempts: Int) {
    precondition(maximumAttempts > 0, "A job needs at least one attempt")
    self.id = id
    self.request = request
    self.maximumAttempts = maximumAttempts
    state = .queued
    attemptCount = 0
  }

  /// Gives a queued job to a runner and returns the attempt that its reports must name.
  @discardableResult
  public mutating func assign(to runner: RunnerID) throws(TransitionError) -> Attempt {
    guard case .queued = state else { throw .notAllowed }
    attemptCount += 1
    let attempt = Attempt(number: attemptCount, runner: runner)
    state = .assigned(attempt)
    return attempt
  }

  /// Answers a runner that wants to change the device.
  ///
  /// The runner repeats the question if the answer got lost, so asking again in the same attempt
  /// is not an error.
  public mutating func requestStart(
    attempt number: Int, runner: RunnerID
  ) throws(TransitionError) -> StartDecision {
    let attempt = try currentAttempt(number, runner)
    if attempt.isCancellationRequested || attempt.outcome != nil { return .refused }
    state = .running(attempt)
    return .confirmed
  }

  /// Stores how the work ended. The runner calls this before it cleans up.
  public mutating func reportOutcome(
    _ outcome: JobOutcome, attempt number: Int, runner: RunnerID
  ) throws(TransitionError) {
    var attempt = try currentAttempt(number, runner)
    if let decided = attempt.outcome {
      guard decided == outcome else { throw .outcomeAlreadyDecided(decided) }
      return
    }
    if case .assigned = state, outcome.requiresRunning { throw .notAllowed }
    attempt.outcome = outcome
    replaceAttempt(with: attempt)
  }

  /// Ends the job after the runner has cleaned up, or after cleanup reached its time limit.
  public mutating func finishCleanup(
    attempt number: Int, runner: RunnerID
  ) throws(TransitionError) {
    let attempt = try currentAttempt(number, runner)
    guard let outcome = attempt.outcome else { throw .notAllowed }
    state = .finished(outcome)
  }

  /// Records that the user wants the job to stop.
  ///
  /// A queued job ends at once. Otherwise the runner stops the work, reports the outcome, and
  /// cleans up. A cancellation after the outcome is decided has no effect.
  public mutating func requestCancellation() throws(TransitionError) {
    switch state {
    case .queued:
      state = .finished(.cancelled)
    case .assigned(var attempt), .running(var attempt):
      guard attempt.outcome == nil else { return }
      attempt.isCancellationRequested = true
      replaceAttempt(with: attempt)
    case .finished:
      throw .notAllowed
    }
  }

  /// Ends a job that waited in the queue for too long.
  public mutating func expireInQueue() throws(TransitionError) {
    guard case .queued = state else { throw .notAllowed }
    state = .finished(.timedOut)
  }

  /// Handles a runner that missed its heartbeats or started a new session.
  ///
  /// A running job never returns to the queue, because the first run may still be active on the
  /// device.
  public mutating func loseRunner(attempt number: Int, runner: RunnerID) throws(TransitionError) {
    let attempt = try currentAttempt(number, runner)
    if let outcome = attempt.outcome {
      state = .finished(outcome)
    } else if attempt.isCancellationRequested {
      state = .finished(.cancelled)
    } else if case .assigned = state, attemptCount < maximumAttempts {
      state = .queued
    } else {
      state = .finished(.infrastructureError)
    }
  }

  /// Ends the job of a runner that is still connected but ignores its time limits.
  public mutating func endOverdueAttempt(
    attempt number: Int, runner: RunnerID
  ) throws(TransitionError) {
    let attempt = try currentAttempt(number, runner)
    state = .finished(attempt.outcome ?? .infrastructureError)
  }

  private func currentAttempt(
    _ number: Int, _ runner: RunnerID
  ) throws(TransitionError) -> Attempt {
    switch state {
    case .assigned(let attempt), .running(let attempt):
      guard attempt.number == number, attempt.runner == runner else { throw .staleAttempt }
      return attempt
    case .queued, .finished:
      throw .notAllowed
    }
  }

  private mutating func replaceAttempt(with attempt: Attempt) {
    switch state {
    case .assigned: state = .assigned(attempt)
    case .running: state = .running(attempt)
    case .queued, .finished: preconditionFailure("Only an active job has an attempt")
    }
  }
}
