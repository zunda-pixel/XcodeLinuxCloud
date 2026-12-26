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
    case finished(Ending)
  }

  /// One assignment of the job to a runner.
  public struct Attempt: Hashable, Sendable, Codable {
    public let number: Int
    public let runner: RunnerID
    public let placement: JobPlacement
    /// Whether the runner was allowed to change the device.
    public internal(set) var hasStarted = false
    public internal(set) var isCancellationRequested = false
    /// Known before cleanup begins. Nothing that happens later changes it.
    public internal(set) var conclusion: JobConclusion?
  }

  public struct Ending: Hashable, Sendable, Codable {
    public let conclusion: JobConclusion
    /// The attempt that led to this ending, or `nil` if the job ended in the queue.
    public let attempt: Attempt?
    /// Whether the coordinator gave up on the runner before it confirmed its cleanup.
    public let isAbandoned: Bool
    /// Identifies the content of the one report that may follow if the attempt was abandoned.
    public internal(set) var lateReport: ContentDigest?

    /// Whether the work may still be active on the device. The runner reports only after cleanup.
    public var mayStillBeRunning: Bool {
      isAbandoned && attempt?.hasStarted == true && lateReport == nil
    }
  }

  public enum StartDecision: Hashable, Sendable {
    /// The runner may change the device.
    case confirmed
    /// The runner must drop the job without touching the device.
    case refused
  }

  public enum CancellationDecision: String, Hashable, Sendable, Codable {
    /// The job ended at once.
    case cancelled
    /// The runner must stop the work first.
    case requested
    /// The outcome was already decided and does not change.
    case tooLate
  }

  public enum LateReportDecision: Hashable, Sendable {
    case accepted
    /// The same report arrived before.
    case alreadyAccepted
  }

  public enum TransitionError: Error, Hashable, Sendable {
    /// The job is not in a state that allows the change.
    case notAllowed
    /// The report belongs to another attempt or comes from another runner.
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
  public mutating func assign(
    to runner: RunnerID, placement: JobPlacement
  ) throws(TransitionError) -> Attempt {
    guard case .queued = state else { throw .notAllowed }
    attemptCount += 1
    let attempt = Attempt(number: attemptCount, runner: runner, placement: placement)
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
    var attempt = try currentAttempt(number, runner)
    if attempt.isCancellationRequested || attempt.conclusion != nil { return .refused }
    attempt.hasStarted = true
    state = .running(attempt)
    return .confirmed
  }

  /// Stores how the work ended. The runner calls this at the latest while it cleans up.
  ///
  /// Reporting the same outcome again changes nothing.
  public mutating func reportConclusion(
    _ conclusion: JobConclusion, attempt number: Int, runner: RunnerID
  ) throws(TransitionError) {
    var attempt = try currentAttempt(number, runner)
    if let decided = attempt.conclusion {
      guard decided.outcome == conclusion.outcome else {
        throw .outcomeAlreadyDecided(decided.outcome)
      }
      return
    }
    if case .assigned = state, conclusion.outcome.requiresStart { throw .notAllowed }
    guard request.work.canEnd(as: conclusion.outcome) else { throw .notAllowed }
    // Only the user cancels a job, and the coordinator stores that before the runner learns of it.
    if conclusion.outcome == .cancelled, !attempt.isCancellationRequested { throw .notAllowed }
    attempt.conclusion = conclusion
    replaceAttempt(with: attempt)
  }

  /// Ends the job after the runner has cleaned up, or after cleanup reached its time limit.
  ///
  /// The runner repeats this if the answer got lost.
  public mutating func finishCleanup(
    attempt number: Int, runner: RunnerID
  ) throws(TransitionError) {
    if case .finished(let ending) = state, !ending.isAbandoned, let attempt = ending.attempt,
      attempt.number == number, attempt.runner == runner
    {
      return
    }
    let attempt = try currentAttempt(number, runner)
    guard let conclusion = attempt.conclusion else { throw .notAllowed }
    finish(conclusion, attempt: attempt)
  }

  /// Records that the user wants the job to stop.
  @discardableResult
  public mutating func requestCancellation() throws(TransitionError) -> CancellationDecision {
    switch state {
    case .queued:
      finish(JobConclusion(.cancelled), attempt: nil)
      return .cancelled
    case .assigned(var attempt), .running(var attempt):
      guard attempt.conclusion == nil else { return .tooLate }
      attempt.isCancellationRequested = true
      replaceAttempt(with: attempt)
      return .requested
    case .finished:
      throw .notAllowed
    }
  }

  /// Ends a job that waited in the queue for too long.
  public mutating func expireInQueue() throws(TransitionError) {
    guard case .queued = state else { throw .notAllowed }
    finish(JobConclusion(.timedOut, reason: "No runner took the job in time"), attempt: nil)
  }

  /// Handles a runner that missed its heartbeats or started a new session.
  ///
  /// A running job never returns to the queue, because the first run may still be active on the
  /// device.
  public mutating func loseRunner(attempt number: Int, runner: RunnerID) throws(TransitionError) {
    let attempt = try currentAttempt(number, runner)
    if case .assigned = state, attempt.conclusion == nil, !attempt.isCancellationRequested,
      attemptCount < maximumAttempts
    {
      state = .queued
    } else {
      giveUp(on: attempt, reason: "The connection to the runner was lost")
    }
  }

  /// Ends the job of a runner that is still connected but ignores its time limits.
  public mutating func endOverdueAttempt(
    attempt number: Int, runner: RunnerID
  ) throws(TransitionError) {
    giveUp(on: try currentAttempt(number, runner), reason: "The runner exceeded its time limits")
  }

  /// Accepts one report from a runner that the coordinator had given up on.
  ///
  /// The runner sends it after it has cleaned up. The outcome of the job does not change.
  ///
  /// - Parameter content: The digest of the report, which recognizes a report that is sent again.
  public mutating func acceptLateReport(
    _ content: ContentDigest, attempt number: Int, runner: RunnerID
  ) throws(TransitionError) -> LateReportDecision {
    guard case .finished(var ending) = state, let attempt = ending.attempt else {
      throw .notAllowed
    }
    guard attempt.number == number, attempt.runner == runner else { throw .staleAttempt }
    if ending.lateReport == content { return .alreadyAccepted }
    guard ending.isAbandoned, ending.lateReport == nil else { throw .notAllowed }
    ending.lateReport = content
    state = .finished(ending)
    return .accepted
  }

  private mutating func giveUp(on attempt: Attempt, reason: String) {
    let fallback =
      attempt.isCancellationRequested
      ? JobConclusion(.cancelled) : JobConclusion(.infrastructureError, reason: reason)
    finish(attempt.conclusion ?? fallback, attempt: attempt, isAbandoned: true)
  }

  private mutating func finish(
    _ conclusion: JobConclusion, attempt: Attempt?, isAbandoned: Bool = false
  ) {
    state = .finished(
      Ending(conclusion: conclusion, attempt: attempt, isAbandoned: isAbandoned))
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
