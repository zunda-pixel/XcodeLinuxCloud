import Foundation
import Testing
import XcodeLinuxCloudCore

@Suite("Job lifecycle")
struct JobTests {
  let runner = RunnerID()

  func queued(maximumAttempts: Int = 3) -> Job {
    let artifact = SHA256Digest(of: Data("manifest".utf8))
    return Job(
      request: JobRequest(
        work: .iOSDeviceTests(artifact: artifact),
        requirements: JobRequirements(host: [:], device: [:])),
      maximumAttempts: maximumAttempts)
  }

  func assigned(maximumAttempts: Int = 3) throws -> Job {
    var job = queued(maximumAttempts: maximumAttempts)
    try job.assign(to: runner)
    return job
  }

  func running() throws -> Job {
    var job = try assigned()
    #expect(try job.requestStart(attempt: 1, runner: runner) == .confirmed)
    return job
  }

  func finished() throws -> Job {
    var job = try running()
    try job.reportOutcome(.passed, attempt: 1, runner: runner)
    try job.finishCleanup(attempt: 1, runner: runner)
    return job
  }

  @Test("A run ends with the reported outcome after cleanup", arguments: JobOutcome.allCases)
  func completeRun(outcome: JobOutcome) throws {
    var job = try running()
    try job.reportOutcome(outcome, attempt: 1, runner: runner)
    #expect(job.state != .finished(outcome))
    try job.finishCleanup(attempt: 1, runner: runner)
    #expect(job.state == .finished(outcome))
  }

  @Test("Repeating a request to start gives the same answer")
  func repeatedStart() throws {
    var job = try running()
    let before = job
    #expect(try job.requestStart(attempt: 1, runner: runner) == .confirmed)
    #expect(job == before)
  }

  @Test("A cancelled job never starts on the device")
  func cancelledBeforeStart() throws {
    var job = try assigned()
    try job.requestCancellation()
    #expect(try job.requestStart(attempt: 1, runner: runner) == .refused)
    #expect(throws: Job.TransitionError.notAllowed) {
      try job.reportOutcome(.passed, attempt: 1, runner: runner)
    }
    try job.reportOutcome(.cancelled, attempt: 1, runner: runner)
    try job.finishCleanup(attempt: 1, runner: runner)
    #expect(job.state == .finished(.cancelled))
  }

  @Test("A lost confirmation followed by a cancellation refuses the repeated request")
  func cancelledAfterLostConfirmation() throws {
    var job = try running()
    try job.requestCancellation()
    #expect(try job.requestStart(attempt: 1, runner: runner) == .refused)
  }

  @Test("A queued job is cancelled at once")
  func cancelInQueue() throws {
    var job = queued()
    try job.requestCancellation()
    #expect(job.state == .finished(.cancelled))
  }

  @Test("A queued job that waits too long times out")
  func expireInQueue() throws {
    var job = queued()
    try job.expireInQueue()
    #expect(job.state == .finished(.timedOut))
  }

  @Test("The first outcome wins, and the same report may arrive twice")
  func firstOutcomeWins() throws {
    var job = try running()
    try job.reportOutcome(.passed, attempt: 1, runner: runner)
    try job.reportOutcome(.passed, attempt: 1, runner: runner)
    #expect(throws: Job.TransitionError.outcomeAlreadyDecided(.passed)) {
      try job.reportOutcome(.timedOut, attempt: 1, runner: runner)
    }
    try job.requestCancellation()
    try job.finishCleanup(attempt: 1, runner: runner)
    #expect(job.state == .finished(.passed))
  }

  @Test("Results of a job that never started are rejected", arguments: JobOutcome.allCases)
  func outcomeBeforeStart(outcome: JobOutcome) throws {
    var job = try assigned()
    if [.passed, .testsFailed, .buildFailed].contains(outcome) {
      #expect(throws: Job.TransitionError.notAllowed) {
        try job.reportOutcome(outcome, attempt: 1, runner: runner)
      }
    } else {
      try job.reportOutcome(outcome, attempt: 1, runner: runner)
    }
  }

  @Test("Losing a runner before the start queues the job again, up to the limit")
  func loseAssignedRunner() throws {
    var job = queued(maximumAttempts: 2)
    try job.assign(to: runner)
    try job.loseRunner(attempt: 1, runner: runner)
    #expect(job.state == .queued)
    #expect(try job.assign(to: runner).number == 2)
    try job.loseRunner(attempt: 2, runner: runner)
    #expect(job.state == .finished(.infrastructureError))
  }

  @Test("Losing a runner during a run never queues the job again")
  func loseRunningRunner() throws {
    var job = try running()
    try job.loseRunner(attempt: 1, runner: runner)
    #expect(job.state == .finished(.infrastructureError))
  }

  @Test("Losing a runner after a cancellation cancels the job", arguments: [false, true])
  func loseRunnerAfterCancellation(isRunning: Bool) throws {
    var job = try isRunning ? running() : assigned()
    try job.requestCancellation()
    try job.loseRunner(attempt: 1, runner: runner)
    #expect(job.state == .finished(.cancelled))
  }

  @Test("Losing a runner during cleanup keeps the outcome, even with a cancellation")
  func loseRunnerDuringCleanup() throws {
    var job = try running()
    try job.requestCancellation()
    try job.reportOutcome(.passed, attempt: 1, runner: runner)
    try job.loseRunner(attempt: 1, runner: runner)
    #expect(job.state == .finished(.passed))
  }

  @Test("An overdue attempt ends with its outcome, or as an infrastructure error")
  func overdue() throws {
    var undecided = try running()
    try undecided.endOverdueAttempt(attempt: 1, runner: runner)
    #expect(undecided.state == .finished(.infrastructureError))

    var decided = try running()
    try decided.reportOutcome(.testsFailed, attempt: 1, runner: runner)
    try decided.endOverdueAttempt(attempt: 1, runner: runner)
    #expect(decided.state == .finished(.testsFailed))
  }

  /// Every change that a runner can ask for.
  static let runnerChanges: [@Sendable (inout Job, Int, RunnerID) throws -> Void] = [
    { job, attempt, runner in _ = try job.requestStart(attempt: attempt, runner: runner) },
    { job, attempt, runner in
      try job.reportOutcome(.infrastructureError, attempt: attempt, runner: runner)
    },
    { job, attempt, runner in try job.finishCleanup(attempt: attempt, runner: runner) },
    { job, attempt, runner in try job.loseRunner(attempt: attempt, runner: runner) },
    { job, attempt, runner in try job.endOverdueAttempt(attempt: attempt, runner: runner) },
  ]

  @Test("Reports from an old attempt or another runner change nothing", arguments: 0..<5)
  func staleReports(index: Int) throws {
    var job = try assigned()
    try job.loseRunner(attempt: 1, runner: runner)
    try job.assign(to: runner)
    let before = job
    let change = Self.runnerChanges[index]
    #expect(throws: Job.TransitionError.staleAttempt) { try change(&job, 1, runner) }
    #expect(throws: Job.TransitionError.staleAttempt) { try change(&job, 3, runner) }
    #expect(throws: Job.TransitionError.staleAttempt) { try change(&job, 2, RunnerID()) }
    #expect(job == before)
  }

  @Test("A finished or queued job accepts no change from a runner", arguments: 0..<5)
  func changesWithoutAttempt(index: Int) throws {
    let change = Self.runnerChanges[index]
    for var job in [try finished(), queued()] {
      let before = job
      #expect(throws: Job.TransitionError.notAllowed) { try change(&job, 1, runner) }
      #expect(job == before)
    }
  }

  @Test("A finished job accepts no change from the coordinator or the user")
  func changesAfterEnd() throws {
    var job = try finished()
    let before = job
    #expect(throws: Job.TransitionError.notAllowed) { try job.assign(to: runner) }
    #expect(throws: Job.TransitionError.notAllowed) { try job.requestCancellation() }
    #expect(throws: Job.TransitionError.notAllowed) { try job.expireInQueue() }
    #expect(job == before)
  }

  @Test("An active job is not assigned twice and does not expire in the queue")
  func activeJob() throws {
    for var job in [try assigned(), try running()] {
      #expect(throws: Job.TransitionError.notAllowed) { try job.assign(to: RunnerID()) }
      #expect(throws: Job.TransitionError.notAllowed) { try job.expireInQueue() }
    }
  }

  @Test("Cleanup cannot finish a job without an outcome")
  func cleanupWithoutOutcome() throws {
    var job = try running()
    #expect(throws: Job.TransitionError.notAllowed) {
      try job.finishCleanup(attempt: 1, runner: runner)
    }
  }

  @Test("A job survives being stored and read again")
  func coding() throws {
    var job = try running()
    try job.requestCancellation()
    for job in [queued(), job, try finished()] {
      let data = try JSONEncoder().encode(job)
      #expect(try JSONDecoder().decode(Job.self, from: data) == job)
    }
  }
}
