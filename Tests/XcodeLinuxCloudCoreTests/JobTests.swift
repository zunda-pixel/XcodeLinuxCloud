import Foundation
import Testing
import XcodeLinuxCloudCore

@Suite("Job lifecycle")
struct JobTests {
  let runner = RunnerID()
  let placement = JobPlacement.device(DeviceID())
  let report = ContentDigest(of: Data("report".utf8))

  func queued(maximumAttempts: Int = 3) -> Job {
    let artifact = ContentDigest(of: Data("manifest".utf8))
    return Job(
      request: JobRequest(work: .iOSDeviceTests(artifact: artifact, deviceRequirements: [:])),
      maximumAttempts: maximumAttempts)
  }

  func assigned(maximumAttempts: Int = 3) throws -> Job {
    var job = queued(maximumAttempts: maximumAttempts)
    try job.assign(to: runner, placement: placement)
    return job
  }

  func running() throws -> Job {
    var job = try assigned()
    #expect(try job.requestStart(attempt: 1, runner: runner) == .confirmed)
    return job
  }

  func finished() throws -> Job {
    var job = try running()
    try job.reportConclusion(JobConclusion(.passed), attempt: 1, runner: runner)
    try job.finishCleanup(attempt: 1, runner: runner)
    return job
  }

  func ending(_ job: Job) throws -> Job.Ending {
    guard case .finished(let ending) = job.state else {
      throw TestError("The job is not finished: \(job.state)")
    }
    return ending
  }

  struct TestError: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }

  static let deviceTestOutcomes = JobOutcome.allCases.filter { $0 != .buildFailed }

  @Test(
    "A run ends with the reported outcome and reason after cleanup", arguments: deviceTestOutcomes)
  func completeRun(outcome: JobOutcome) throws {
    var job = try running()
    if outcome == .cancelled { try job.requestCancellation() }
    let conclusion = JobConclusion(outcome, reason: "Because")
    try job.reportConclusion(conclusion, attempt: 1, runner: runner)
    #expect(throws: TestError.self) { try ending(job) }
    try job.finishCleanup(attempt: 1, runner: runner)
    let ending = try ending(job)
    #expect(ending.conclusion == conclusion)
    #expect(ending.attempt?.placement == placement)
    #expect(!ending.mayStillBeRunning)
  }

  @Test("A job that only runs tests cannot end with a build failure")
  func buildFailure() throws {
    var job = try running()
    #expect(throws: Job.TransitionError.notAllowed) {
      try job.reportConclusion(JobConclusion(.buildFailed), attempt: 1, runner: runner)
    }
  }

  @Test("A runner cannot cancel a job by itself")
  func cancelledByRunner() throws {
    var job = try running()
    #expect(throws: Job.TransitionError.notAllowed) {
      try job.reportConclusion(JobConclusion(.cancelled), attempt: 1, runner: runner)
    }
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
    #expect(try job.requestCancellation() == .requested)
    #expect(try job.requestStart(attempt: 1, runner: runner) == .refused)
    #expect(throws: Job.TransitionError.notAllowed) {
      try job.reportConclusion(JobConclusion(.passed), attempt: 1, runner: runner)
    }
    try job.reportConclusion(JobConclusion(.cancelled), attempt: 1, runner: runner)
    try job.finishCleanup(attempt: 1, runner: runner)
    #expect(try ending(job).conclusion.outcome == .cancelled)
  }

  @Test("A lost confirmation followed by a cancellation refuses the repeated request")
  func cancelledAfterLostConfirmation() throws {
    var job = try running()
    try job.requestCancellation()
    #expect(try job.requestStart(attempt: 1, runner: runner) == .refused)
  }

  @Test("A job in the queue ends at once when it is cancelled or waits too long")
  func endInQueue() throws {
    var cancelled = queued()
    #expect(try cancelled.requestCancellation() == .cancelled)
    #expect(try ending(cancelled).conclusion.outcome == .cancelled)
    var expired = queued()
    try expired.expireInQueue()
    #expect(try ending(expired).conclusion.outcome == .timedOut)
    #expect(try ending(expired).attempt == nil)
  }

  @Test("The first outcome wins, and the same report may arrive twice")
  func firstOutcomeWins() throws {
    var job = try running()
    try job.reportConclusion(JobConclusion(.passed), attempt: 1, runner: runner)
    try job.reportConclusion(JobConclusion(.passed), attempt: 1, runner: runner)
    #expect(throws: Job.TransitionError.outcomeAlreadyDecided(.passed)) {
      try job.reportConclusion(JobConclusion(.timedOut), attempt: 1, runner: runner)
    }
    #expect(try job.requestCancellation() == .tooLate)
    try job.finishCleanup(attempt: 1, runner: runner)
    #expect(try ending(job).conclusion.outcome == .passed)
  }

  @Test("Results of a job that never started are rejected", arguments: deviceTestOutcomes)
  func outcomeBeforeStart(outcome: JobOutcome) throws {
    var job = try assigned()
    if outcome == .cancelled { try job.requestCancellation() }
    if [.passed, .testsFailed].contains(outcome) {
      #expect(throws: Job.TransitionError.notAllowed) {
        try job.reportConclusion(JobConclusion(outcome), attempt: 1, runner: runner)
      }
    } else {
      try job.reportConclusion(JobConclusion(outcome), attempt: 1, runner: runner)
    }
  }

  @Test("Losing a runner before the start queues the job again, up to the limit")
  func loseAssignedRunner() throws {
    var job = try assigned(maximumAttempts: 2)
    try job.loseRunner(attempt: 1, runner: runner)
    #expect(job.state == .queued)
    #expect(try job.assign(to: runner, placement: placement).number == 2)
    try job.loseRunner(attempt: 2, runner: runner)
    let ending = try ending(job)
    #expect(ending.conclusion.outcome == .infrastructureError)
    #expect(ending.conclusion.reason != nil)
    #expect(!ending.mayStillBeRunning)
  }

  @Test("Losing a runner during a run ends the job, which may still be active on the device")
  func loseRunningRunner() throws {
    var job = try running()
    try job.loseRunner(attempt: 1, runner: runner)
    let ending = try ending(job)
    #expect(ending.conclusion.outcome == .infrastructureError)
    #expect(ending.mayStillBeRunning)
  }

  /// The two ways in which the coordinator gives up on a runner.
  static let abandonments: [@Sendable (inout Job, Int, RunnerID) throws -> Void] = [
    { job, attempt, runner in try job.loseRunner(attempt: attempt, runner: runner) },
    { job, attempt, runner in try job.endOverdueAttempt(attempt: attempt, runner: runner) },
  ]

  @Test("Giving up on a runner after a cancellation cancels the job", arguments: 0..<2)
  func abandonAfterCancellation(index: Int) throws {
    for var job in [try running(), try assigned()] {
      try job.requestCancellation()
      try Self.abandonments[index](&job, 1, runner)
      #expect(try ending(job).conclusion.outcome == .cancelled)
    }
  }

  @Test("Giving up on a runner during cleanup keeps the outcome", arguments: 0..<2)
  func abandonDuringCleanup(index: Int) throws {
    var job = try running()
    try job.requestCancellation()
    try job.reportConclusion(JobConclusion(.testsFailed), attempt: 1, runner: runner)
    try Self.abandonments[index](&job, 1, runner)
    #expect(try ending(job).conclusion.outcome == .testsFailed)
    #expect(try ending(job).mayStillBeRunning)
  }

  @Test("One late report is accepted, may be sent again, and does not change the outcome")
  func lateReport() throws {
    var job = try running()
    try job.loseRunner(attempt: 1, runner: runner)
    let conclusion = try ending(job).conclusion
    #expect(throws: Job.TransitionError.staleAttempt) {
      try job.acceptLateReport(report, attempt: 1, runner: RunnerID())
    }
    #expect(throws: Job.TransitionError.staleAttempt) {
      try job.acceptLateReport(report, attempt: 2, runner: runner)
    }
    #expect(try job.acceptLateReport(report, attempt: 1, runner: runner) == .accepted)
    #expect(try job.acceptLateReport(report, attempt: 1, runner: runner) == .alreadyAccepted)
    #expect(throws: Job.TransitionError.notAllowed) {
      try job.acceptLateReport(
        ContentDigest(of: Data("other".utf8)), attempt: 1, runner: runner)
    }
    #expect(try ending(job).conclusion == conclusion)
    #expect(try !ending(job).mayStillBeRunning)
  }

  @Test("A job that ended normally accepts no late report")
  func unexpectedLateReport() throws {
    var inQueue = queued()
    try inQueue.requestCancellation()
    for var job in [try finished(), try running(), queued(), inQueue] {
      #expect(throws: Job.TransitionError.notAllowed) {
        try job.acceptLateReport(report, attempt: 1, runner: runner)
      }
    }
  }

  @Test("The runner may repeat the end of cleanup, but only after a normal end")
  func repeatedCleanup() throws {
    var job = try finished()
    let before = job
    try job.finishCleanup(attempt: 1, runner: runner)
    #expect(job == before)
    #expect(throws: Job.TransitionError.notAllowed) {
      try job.finishCleanup(attempt: 1, runner: RunnerID())
    }
    var lost = try running()
    try lost.loseRunner(attempt: 1, runner: runner)
    #expect(throws: Job.TransitionError.notAllowed) {
      try lost.finishCleanup(attempt: 1, runner: runner)
    }
  }

  /// Every change that a runner can cause, except those with rules of their own.
  static let runnerChanges: [@Sendable (inout Job, Int, RunnerID) throws -> Void] =
    abandonments + [
      { job, attempt, runner in _ = try job.requestStart(attempt: attempt, runner: runner) },
      { job, attempt, runner in
        try job.reportConclusion(
          JobConclusion(.infrastructureError), attempt: attempt, runner: runner)
      },
    ]

  @Test("Reports from an old attempt or another runner change nothing", arguments: 0..<4)
  func staleReports(index: Int) throws {
    var job = try assigned()
    try job.loseRunner(attempt: 1, runner: runner)
    try job.assign(to: runner, placement: placement)
    let before = job
    let change = Self.runnerChanges[index]
    #expect(throws: Job.TransitionError.staleAttempt) { try change(&job, 1, runner) }
    #expect(throws: Job.TransitionError.staleAttempt) { try change(&job, 3, runner) }
    #expect(throws: Job.TransitionError.staleAttempt) { try change(&job, 2, RunnerID()) }
    #expect(job == before)
  }

  @Test("A finished or queued job accepts no change from a runner", arguments: 0..<4)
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
    #expect(throws: Job.TransitionError.notAllowed) {
      try job.assign(to: runner, placement: placement)
    }
    #expect(throws: Job.TransitionError.notAllowed) { try job.requestCancellation() }
    #expect(throws: Job.TransitionError.notAllowed) { try job.expireInQueue() }
    #expect(job == before)
  }

  @Test("An active job is not assigned twice and does not expire in the queue")
  func activeJob() throws {
    for var job in [try assigned(), try running()] {
      #expect(throws: Job.TransitionError.notAllowed) {
        try job.assign(to: RunnerID(), placement: placement)
      }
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
    var cancelled = try running()
    try cancelled.requestCancellation()
    var lost = try running()
    try lost.loseRunner(attempt: 1, runner: runner)
    _ = try lost.acceptLateReport(report, attempt: 1, runner: runner)
    for job in [queued(), cancelled, try finished(), lost] {
      let data = try JSONEncoder().encode(job)
      #expect(try JSONDecoder().decode(Job.self, from: data) == job)
    }
  }
}

@Suite("Time limits")
struct TimeLimitsTests {
  let maximum = TimeLimits(queue: 100, preparation: 50, run: 200, cleanup: 30)

  @Test("A job can shorten its limits but not extend them")
  func shorten() {
    let request = RequestedTimeLimits(queue: 10, preparation: 1000, run: nil)
    #expect(
      maximum.shortened(by: request)
        == TimeLimits(queue: 10, preparation: 50, run: 200, cleanup: 30))
  }

  @Test("Nothing that a runner receives exceeds the maximum")
  func received() {
    let limits = TimeLimits(queue: .max, preparation: .max, run: -1, cleanup: 5).withinMaximum
    #expect(
      limits
        == TimeLimits(
          queue: TimeLimits.maximum.queue, preparation: TimeLimits.maximum.preparation, run: 0,
          cleanup: 5))
  }

  @Test("A negative wish counts as zero")
  func negative() {
    #expect(maximum.shortened(by: RequestedTimeLimits(run: -5)).run == 0)
  }
}
