import Foundation
import Logging
import ServiceLifecycle
import XcodeLinuxCloudCore

/// Gives jobs to runners and notices when one of them is gone (ADR-0002, ADR-0009).
actor RunnerDesk {
  struct Configuration: Sendable {
    /// The most that a job can get. It can ask for less.
    var limits = TimeLimits.maximum
    /// How long a runner may exceed the limits before the coordinator ends the job itself.
    var margin: TimeInterval = 60
    /// A runner that did not ask for instructions for this long is lost. The same time passes after a
    /// start of the coordinator before the runner of an old job counts as lost.
    var patience = Duration.seconds(60)
    /// How long an answer waits for something to happen.
    var waitingTime = Duration.seconds(20)
    var pause = Duration.milliseconds(200)
  }

  private struct Session {
    let id: RunnerSessionID
    var lastPoll: ContinuousClock.Instant
    /// Counts the questions, so that an older one stops waiting when a newer one arrives.
    var polls = 0
  }

  private let store: Store
  private let configuration: Configuration
  private let logger: Logger
  /// For the times that survive a restart.
  private let now: @Sendable () -> Date
  /// For everything else, because somebody can change the date.
  private let uptime: @Sendable () -> ContinuousClock.Instant
  private let startedAt: ContinuousClock.Instant
  /// The clients whose jobs may run. `nil` allows all.
  private let pairedClients: (@Sendable () async -> Set<ClientID>)?
  private var sessions: [RunnerID: Session] = [:]
  /// Counts the assignments, to find the client that has waited longest for one.
  private var assignments = 0
  private var lastAssignment: [ClientID: Int] = [:]
  /// Jobs whose last change could not be stored. A full disk stays full for a while, and one message
  /// for each of them is enough.
  private var failing: Set<JobID> = []

  init(
    store: Store, configuration: Configuration, logger: Logger,
    now: @escaping @Sendable () -> Date = { Date() },
    uptime: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    pairedClients: (@Sendable () async -> Set<ClientID>)?
  ) {
    self.store = store
    self.configuration = configuration
    self.logger = logger
    self.now = now
    self.uptime = uptime
    self.pairedClients = pairedClients
    startedAt = uptime()
  }

  // MARK: Runners

  /// A new process of the runner, or the same one after a restart of the coordinator.
  func begin(_ session: RunnerSessionID, of runner: RunnerID, _ greeting: RunnerGreeting) async {
    // The same request sent again changes nothing.
    guard sessions[runner]?.id != session else { return }
    sessions[runner] = Session(id: session, lastPoll: uptime())
    for (stored, attempt) in await store.activeJobs()
    where attempt.runner == runner
      && !greeting.active.contains(AttemptReference(stored, attempt))
    {
      await lose(stored, attempt)
    }
  }

  /// Waits until there is something to do, or until the runner should ask again.
  ///
  /// - Parameter isConnected: Whether somebody still waits for the answer. A job must not go to a
  ///   runner that is gone or whose token was revoked.
  func instructions(
    for runner: RunnerID, session: RunnerSessionID, poll: RunnerPoll,
    isConnected: @Sendable () -> Bool = { true }
  ) async throws -> RunnerInstructions {
    try check(session, of: runner)
    sessions[runner]?.polls += 1
    let number = sessions[runner]?.polls
    let end = ContinuousClock.now + configuration.waitingTime
    // A full disk stays full for a while. One attempt and one message for each question are enough.
    var canAssign = true
    while isConnected() {
      sessions[runner]?.lastPoll = uptime()
      let instructions = try await instructions(
        for: runner, poll, canAssign: &canAssign, isConnected: isConnected)
      if !instructions.isEmpty || ContinuousClock.now >= end { return instructions }
      try await Task.sleep(for: configuration.pause)
      // The runner has asked again, or has started again. Nobody reads this answer.
      guard sessions[runner]?.id == session, sessions[runner]?.polls == number else { break }
      // The end of the coordinator must not wait for this answer.
      if Task.isShuttingDownGracefully { break }
    }
    return RunnerInstructions()
  }

  private func instructions(
    for runner: RunnerID, _ poll: RunnerPoll, canAssign: inout Bool,
    isConnected: @Sendable () -> Bool
  ) async throws -> RunnerInstructions {
    let jobs = await store.activeJobs()
    let own = jobs.filter { $0.attempt.runner == runner }
    let current = Dictionary(
      uniqueKeysWithValues: own.map { (AttemptReference($0.stored, $0.attempt), $0.attempt) })
    var result = RunnerInstructions()
    for active in poll.active where !active.isStopping {
      if let attempt = current[active.attempt] {
        if attempt.isCancellationRequested, attempt.conclusion == nil {
          result.cancelled.append(active.attempt)
        }
      } else if await store.isAbandoned(active.attempt, by: runner) {
        result.abandoned.append(active.attempt)
      }
    }

    let known = Set(poll.active.map(\.attempt))
    for (stored, attempt) in own where !known.contains(AttemptReference(stored, attempt)) {
      if attempt.hasStarted || attempt.conclusion != nil {
        // The runner has forgotten it. Whatever it did on the iPhone is over or unknown.
        await lose(stored, attempt)
      } else if poll.isAvailable(attempt.placement) {
        // The answer with this job got lost.
        result.assignment = assignment(stored, attempt)
      } else {
        // The runner could not take it, because the device has changed. The job waits for another one.
        await lose(stored, attempt)
      }
    }
    if result.assignment == nil, canAssign {
      do { result.assignment = try await assign(to: runner, poll, isConnected) } catch {
        canAssign = false
        // The rest of the answer is still right.
        logger.error("A job could not be assigned", metadata: ["error": "\(error)"])
      }
    }
    return result
  }

  private func assign(
    to runner: RunnerID, _ poll: RunnerPoll, _ isConnected: @Sendable () -> Bool
  ) async throws -> RunnerInstructions.Assignment? {
    let clients = await pairedClients?()
    guard
      let (stored, attempt) = try await store.assignNextJob(
        to: runner, poll, clients: clients, lastAssignment: lastAssignment,
        isConnected: isConnected)
    else { return nil }
    assignments += 1
    lastAssignment[stored.client] = assignments
    logger.info(
      "Gave a job to a runner",
      metadata: ["job": "\(stored.id)", "attempt": "\(attempt.number)", "runner": "\(runner)"])
    return assignment(stored, attempt)
  }

  private func assignment(
    _ stored: StoredJob, _ attempt: Job.Attempt
  ) -> RunnerInstructions.Assignment {
    .init(
      attempt: AttemptReference(stored, attempt), placement: attempt.placement,
      work: stored.job.request.work,
      limits: configuration.limits.shortened(by: stored.job.request.limits))
  }

  /// A runner whose session is not current must not change anything.
  func check(_ session: RunnerSessionID, of runner: RunnerID) throws {
    guard let current = sessions[runner] else { throw APIError(.unknownSession) }
    guard current.id == session else { throw APIError(.replacedSession) }
  }

  // MARK: Time

  /// Ends what takes too long. Call this again and again.
  func checkTimes() async {
    await cancelJobsOfOthers()
    let now = now()
    for stored in await store.queuedJobs() {
      let limit = configuration.limits.shortened(by: stored.job.request.limits).queue
      let start = stored.requeuedAt ?? stored.submittedAt
      guard now.timeIntervalSince(start) > TimeInterval(limit) else { continue }
      await change(stored, "Ended a job that waited too long") { try $0.expireInQueue() }
    }
    for (stored, attempt) in await store.activeJobs() {
      let lastPoll = sessions[attempt.runner]?.lastPoll ?? startedAt
      if uptime() - lastPoll > configuration.patience {
        await lose(stored, attempt)
      } else if now > deadline(of: stored, attempt) {
        await change(stored, "Ended a job whose runner exceeded its time") {
          try $0.endOverdueAttempt(attempt: attempt.number, runner: attempt.runner)
        }
      }
    }
  }

  /// Nobody can read the results of a client whose token was revoked, and the token may have been
  /// stolen.
  private func cancelJobsOfOthers() async {
    // Before the clients, or the job of one that has just been paired could look like that of another.
    let jobs = await store.jobsToCancel()
    guard !jobs.isEmpty, let clients = await pairedClients?() else { return }
    for stored in jobs where !clients.contains(stored.client) {
      await change(stored, "Cancelled a job of a client that is no longer paired") {
        try $0.requestCancellation()
      }
    }
  }

  private func deadline(of stored: StoredJob, _ attempt: Job.Attempt) -> Date {
    let limits = configuration.limits.shortened(by: stored.job.request.limits)
    let assignedAt = stored.assignedAt ?? stored.submittedAt
    let preparation = TimeInterval(limits.preparation)
    let time =
      stored.startedAt.map { $0 + TimeInterval(limits.run) } ?? (assignedAt + preparation)
    return time + TimeInterval(limits.cleanup) + configuration.margin
  }

  private func lose(_ stored: StoredJob, _ attempt: Job.Attempt) async {
    await change(stored, "Lost the runner of a job") {
      try $0.loseRunner(attempt: attempt.number, runner: attempt.runner)
    }
  }

  private func change(
    _ stored: StoredJob, _ message: Logger.Message,
    _ change: @Sendable @escaping (inout Job) throws -> Void
  ) async {
    do {
      try await store.update(stored.id, change)
      failing.remove(stored.id)
      logger.warning(message, metadata: ["job": "\(stored.id)"])
    } catch is Job.TransitionError {
      // The job has changed in the meantime, so this is no longer necessary.
      failing.remove(stored.id)
    } catch {
      // The next check tries again.
      guard failing.insert(stored.id).inserted else { return }
      logger.error(
        "A job could not be changed", metadata: ["job": "\(stored.id)", "error": "\(error)"])
    }
  }
}

extension RunnerPoll {
  fileprivate func isAvailable(_ placement: JobPlacement) -> Bool {
    capabilities.devices.contains {
      .device($0.id) == placement && $0.capabilities.availability == .available
    }
  }
}

extension AttemptReference {
  init(_ stored: StoredJob, _ attempt: Job.Attempt) {
    self.init(job: stored.id, number: attempt.number)
  }
}

/// A job that a runner has, and its attempt.
typealias ActiveJob = (stored: StoredJob, attempt: Job.Attempt)

extension Store {
  fileprivate func activeJobs() -> [ActiveJob] {
    records.compactMap { stored in
      switch stored.job.state {
      case .assigned(let attempt), .running(let attempt): (stored, attempt)
      case .queued, .finished: nil
      }
    }
  }

  /// Gives a job that fits to a free device of the runner.
  ///
  /// The clients take turns, so that one with many jobs does not keep the others waiting. For each
  /// client, the oldest job comes first.
  ///
  /// This happens in one step. With a pause between the look at the devices and the assignment, two
  /// questions at the same time could both see a free device. The same is true for the token of the
  /// runner: once it is revoked, no job goes to it.
  fileprivate func assignNextJob(
    to runner: RunnerID, _ poll: RunnerPoll, clients: Set<ClientID>?,
    lastAssignment: [ClientID: Int], isConnected: @Sendable () -> Bool
  ) throws -> ActiveJob? {
    guard isConnected() else { return nil }
    // The runner may not know yet that a device has a job. The other way round, it can still work on
    // one that the coordinator has given up.
    let listed = Set(poll.active.map(\.attempt))
    let occupied = Set(
      records.flatMap { stored in
        ([stored.attempt].compactMap(\.self) + (stored.returnedAttempts ?? [])).filter {
          let isCurrent = !stored.isFinished && $0 == stored.attempt
          return $0.runner == runner
            && (isCurrent || listed.contains(AttemptReference(stored, $0)))
        }.map(\.placement)
      })
    var free = poll.capabilities
    free.devices.removeAll { occupied.contains(.device($0.id)) }
    guard !free.devices.isEmpty else { return nil }
    // Sorting keeps the order of the jobs of one client.
    let jobs = queuedJobs().enumerated().sorted {
      (lastAssignment[$0.element.client] ?? 0, $0.offset)
        < (lastAssignment[$1.element.client] ?? 0, $1.offset)
    }.map(\.element)
    for stored in jobs where clients?.contains(stored.client) != false {
      guard let placement = stored.job.request.placement(on: free) else { continue }
      let attempt = try update(stored.id) { try $0.assign(to: runner, placement: placement) }
      return (stored, attempt)
    }
    return nil
  }

  /// The unfinished jobs that nobody has cancelled yet.
  fileprivate func jobsToCancel() -> [StoredJob] {
    records.filter { stored in
      !stored.isFinished
        && stored.attempt?.isCancellationRequested != true && stored.attempt?.conclusion == nil
    }
  }

  fileprivate func queuedJobs() -> [StoredJob] {
    Self.sorted(records.filter { $0.job.state == .queued })
  }

  /// Whether the coordinator ended the attempt, or has given the job to somebody else or forgotten it.
  /// A job that ended normally is only a matter of an answer that got lost.
  fileprivate func isAbandoned(_ reference: AttemptReference, by runner: RunnerID) -> Bool {
    guard let stored = record(reference.job) else { return true }
    guard case .finished(let ending) = stored.job.state, let attempt = ending.attempt,
      attempt.number == reference.number, attempt.runner == runner
    else { return true }
    return ending.isAbandoned
  }
}
