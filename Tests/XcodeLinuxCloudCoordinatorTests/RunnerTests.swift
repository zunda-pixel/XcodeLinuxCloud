import Foundation
import Logging
import NIOConcurrencyHelpers
import Testing
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudCoordinator
@testable import XcodeLinuxCloudRunner

/// The part of a coordinator that serves runners, with a client that has uploaded an artifact.
final class RunnerFixture: Sendable {
  /// The path of a socket has at most 107 bytes.
  let root = URL(filePath: "/tmp").appending(path: "xlc-\(UUID().uuidString.prefix(8))")
  let store: Store
  let desk: RunnerDesk
  let credentials: CredentialStore
  let client = ClientID()
  let device = DeviceID()
  let artifact: ContentDigest
  private let clock: NIOLockedValueBox<Date>
  private let uptimeClock: NIOLockedValueBox<ContinuousClock.Instant>
  private let service: Task<Void, any Error>

  static var configuration: RunnerDesk.Configuration {
    .init(
      limits: TimeLimits(queue: 1000, preparation: 100, run: 200, cleanup: 50), margin: 10,
      patience: .seconds(60), waitingTime: .milliseconds(400), pause: .milliseconds(20))
  }

  init(
    limits: StoreLimits = StoreFixture.limits,
    configuration: RunnerDesk.Configuration = configuration
  ) async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let clock = NIOLockedValueBox(Date(timeIntervalSince1970: 1_800_000_000))
    self.clock = clock
    let now: @Sendable () -> Date = { clock.withLockedValue { $0 } }
    store = try Store(
      directory: root.appending(path: "store"), limits: limits, now: now, freeBytes: { .max })
    credentials = try CredentialStore(directory: root.appending(path: "access"))
    var logger = Logger(label: "test")
    logger.logLevel = .critical
    let uptimeClock = NIOLockedValueBox(ContinuousClock.now)
    self.uptimeClock = uptimeClock
    desk = RunnerDesk(
      store: store, configuration: configuration, logger: logger, now: now,
      uptime: { uptimeClock.withLockedValue { $0 } }, pairedClients: nil)
    let directory = root.appending(path: "runners")
    try RunnerService.prepare(directory)
    let service = RunnerService(
      directory: directory, store: store, desk: desk, credentials: credentials, limits: limits,
      logger: logger)
    self.service = Task { try await service.run() }
    artifact = try await Self.upload(to: store, client)
    let path = RunnerService.socket(in: directory)
    while (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? Int
      != 0o660
    { try await Task.sleep(for: .milliseconds(5)) }
  }

  static func upload(to store: Store, _ client: ClientID) async throws -> ContentDigest {
    for content in StoreFixture.contents {
      _ = try await store.upload(
        ContentDigest(of: content), size: Int64(content.count), from: client,
        body: AsyncStream {
          $0.yield(content)
          $0.finish()
        })
    }
    let (data, id) = try StoreFixture.manifest()
    try await store.acceptManifest(data, id: id, from: client)
    return id
  }

  func stop() async {
    service.cancel()
    _ = await service.result
    try? FileManager.default.removeItem(at: root)
  }

  var now: @Sendable () -> Date { { [clock] in clock.withLockedValue { $0 } } }

  var uptime: @Sendable () -> ContinuousClock.Instant {
    { [uptimeClock] in uptimeClock.withLockedValue { $0 } }
  }

  func advance(by seconds: TimeInterval) {
    changeDate(by: seconds)
    uptimeClock.withLockedValue { $0 += .seconds(seconds) }
  }

  /// Somebody sets the clock of the PC.
  func changeDate(by seconds: TimeInterval) { clock.withLockedValue { $0 += seconds } }

  func submit(
    model: String? = nil, limits: RequestedTimeLimits = .init()
  ) async throws -> JobID {
    // The order of two jobs from the same moment depends on chance.
    advance(by: 0.01)
    var requirements: [CapabilityKey: CapabilityRequirement] = [:]
    if let model { requirements[CapabilityKey("device.model")!] = .equals(.text(model)) }
    return try await store.submit(
      JobRequest(
        work: .iOSDeviceTests(artifact: artifact, deviceRequirements: requirements), limits: limits),
      from: client
    ).id
  }

  func runner() async throws -> RunnerConnection {
    let (_, token) = try await credentials.issue(
      .runner(RunnerID()), name: MachineName("Runner")!)
    return connection(token)
  }

  func connection(_ token: Secret) -> RunnerConnection {
    RunnerConnection(directory: root.appending(path: "runners"), token: token)
  }

  func poll(
    _ active: [RunnerPoll.ActiveAttempt] = [],
    _ availability: DeviceCapabilities.Availability = .available, device: DeviceID? = nil
  ) -> RunnerPoll {
    RunnerPoll(
      capabilities: .init(
        host: [:],
        devices: [
          .init(
            id: device ?? self.device,
            capabilities: .init(
              availability: availability,
              values: [CapabilityKey("device.model")!: .text("iPhone16,1")]))
        ]), active: active)
  }

  func state(_ job: JobID) async throws -> Job.State {
    try await store.job(job, of: client).job.state
  }
}

@Suite("Runners and their jobs", .timeLimit(.minutes(1)))
struct RunnerTests {
  /// - Parameter waitingTime: A long one shows that something ended the waiting, also on a machine
  ///   that is slow.
  func withFixture(
    limits: StoreLimits = StoreFixture.limits, waitingTime: Duration = .milliseconds(400),
    _ test: (RunnerFixture) async throws -> Void
  ) async throws {
    var configuration = RunnerFixture.configuration
    configuration.waitingTime = waitingTime
    let fixture = try await RunnerFixture(limits: limits, configuration: configuration)
    do { try await test(fixture) } catch {
      await fixture.stop()
      throw error
    }
    await fixture.stop()
  }

  func expectRefusal(
    _ code: APIError.Code, sourceLocation: SourceLocation = #_sourceLocation,
    _ operation: () async throws -> Void
  ) async {
    var error: (any Error)?
    do { try await operation() } catch let thrown { error = thrown }
    guard case RunnerConnection.Failure.refused(let refusal)? = error else {
      Issue.record("Unexpected \(String(describing: error))", sourceLocation: sourceLocation)
      return
    }
    #expect(refusal.code == code, sourceLocation: sourceLocation)
  }

  /// Takes the next job and starts it.
  func start(
    _ fixture: RunnerFixture, _ runner: RunnerConnection
  ) async throws -> AttemptReference {
    let instructions = try await runner.instructions(fixture.poll())
    let attempt = try #require(instructions.assignment).attempt
    #expect(try await runner.mayStart(attempt))
    return attempt
  }

  static let report = TestReport(cases: [
    .init(className: "Tests", methodName: "testA", status: .passed, seconds: 1)
  ])

  @Test("A runner takes a job, reads its files, and reports the results")
  func wholeWay() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit(limits: .init(run: 30))
      let runner = try await fixture.runner()
      try await runner.begin()
      let assignment = try #require(try await runner.instructions(fixture.poll()).assignment)
      #expect(assignment.attempt == AttemptReference(job: job, number: 1))
      #expect(assignment.placement == .device(fixture.device))
      #expect(assignment.limits.run == 30)
      #expect(assignment.limits.cleanup == 50)

      let manifest = try await runner.manifest(assignment.attempt, id: fixture.artifact)
      let directory = fixture.root.appending(path: "files")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      for (index, file) in manifest.files.enumerated() {
        let url = directory.appending(path: "\(index)")
        try await runner.download(file, of: assignment.attempt, to: url)
        #expect(ContentDigest(of: try Data(contentsOf: url)) == file.sha256)
      }

      #expect(try await runner.mayStart(assignment.attempt))
      // The answer can get lost, so the question may come again.
      #expect(try await runner.mayStart(assignment.attempt))
      try await runner.conclude(assignment.attempt, JobConclusion(.passed))
      try await runner.send(Self.report, of: assignment.attempt)
      try await runner.send(log: Data("output".utf8), of: assignment.attempt)
      try await runner.end(assignment.attempt)
      try await runner.end(assignment.attempt)

      guard case .finished(let ending) = try await fixture.state(job) else {
        Issue.record("The job is not finished")
        return
      }
      #expect(ending.conclusion.outcome == .passed)
      #expect(!ending.isAbandoned)
      let file = try await fixture.store.report(of: job, client: fixture.client)
      let data = try #require(try file.handle.readToEnd())
      #expect(try APICoding.decode(TestReport.self, from: data) == Self.report)
      let log = try await fixture.store.log(of: job, client: fixture.client)
      #expect(try log.handle.readToEnd() == Data("output".utf8))
      // Nothing more can be said about it, and nobody else may see it.
      await expectRefusal(.unknownJob) {
        try await runner.send(Self.report, of: assignment.attempt)
      }
      await #expect(throws: StoreError.unknownJob) {
        try await fixture.store.log(of: job, client: ClientID())
      }
    }
  }

  @Test("A question without work waits, and a new job ends the waiting")
  func waiting() async throws {
    try await withFixture { fixture in
      let runner = try await fixture.runner()
      try await runner.begin()
      let start = ContinuousClock.now
      #expect(try await runner.instructions(fixture.poll()).isEmpty)
      #expect(ContinuousClock.now - start > .milliseconds(300))
      async let instructions = runner.instructions(fixture.poll())
      try await Task.sleep(for: .milliseconds(100))
      let job = try await fixture.submit()
      #expect(try await instructions.assignment?.attempt.job == job)
    }
  }

  @Test("A device gets one job at a time, and only if it fits")
  func devices() async throws {
    try await withFixture { fixture in
      let other = try await fixture.submit(model: "iPhone17,1")
      let first = try await fixture.submit(model: "iPhone16,1")
      let second = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      #expect(try await runner.instructions(fixture.poll([], .leased)).isEmpty)
      let attempt = try await start(fixture, runner)
      #expect(attempt.job == first)
      // The runner still says that the device is free.
      let active = [RunnerPoll.ActiveAttempt(attempt, isStopping: false)]
      #expect(try await runner.instructions(fixture.poll(active)).isEmpty)
      try await runner.conclude(attempt, JobConclusion(.testsFailed))
      #expect(try await runner.instructions(fixture.poll(active)).isEmpty)
      try await runner.end(attempt)
      #expect(try await runner.instructions(fixture.poll()).assignment?.attempt.job == second)
      #expect(try await fixture.state(other) == .queued)
    }
  }

  @Test("Many questions at once do not give two jobs to one device")
  func simultaneousQuestions() async throws {
    try await withFixture { fixture in
      for _ in 0..<3 { _ = try await fixture.submit() }
      let runner = try await fixture.runner()
      try await runner.begin()
      try await withThrowingTaskGroup { group in
        for _ in 0..<20 {
          group.addTask { _ = try await runner.instructions(fixture.poll()) }
        }
        try await group.waitForAll()
      }
      let states = await fixture.store.jobs(of: fixture.client).map(\.job.state)
      #expect(states.filter { $0 != .queued }.count == 1)
    }
  }

  @Test("If the answer with a job gets lost, the next one contains the same attempt")
  func lostAnswer() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      for _ in 0..<3 {
        let attempt = try await runner.instructions(fixture.poll()).assignment?.attempt
        #expect(attempt == AttemptReference(job: job, number: 1))
      }
    }
  }

  @Test("A runner hears of a cancellation until it stops")
  func cancellation() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      let active = [RunnerPoll.ActiveAttempt(attempt, isStopping: false)]
      async let instructions = runner.instructions(fixture.poll(active, .leased))
      try await Task.sleep(for: .milliseconds(100))
      #expect(try await fixture.store.cancel(job, of: fixture.client) == .requested)
      #expect(try await instructions == RunnerInstructions(cancelled: [attempt]))
      let stopping = [RunnerPoll.ActiveAttempt(attempt, isStopping: true)]
      #expect(try await runner.instructions(fixture.poll(stopping, .leased)).isEmpty)
      try await runner.conclude(attempt, JobConclusion(.cancelled))
      try await runner.end(attempt)
      guard case .finished(let ending) = try await fixture.state(job) else { return }
      #expect(ending.conclusion.outcome == .cancelled)
    }
  }

  @Test("A job that was cancelled before the start does not touch the device")
  func cancelledBeforeStart() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try #require(try await runner.instructions(fixture.poll()).assignment).attempt
      _ = try await fixture.store.cancel(job, of: fixture.client)
      #expect(try await !runner.mayStart(attempt))
    }
  }

  @Test("After a restart of the runner, a waiting job runs again, and a running one does not")
  func newSession() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let (_, token) = try await fixture.credentials.issue(
        .runner(RunnerID()), name: MachineName("Runner")!)
      let first = fixture.connection(token)
      try await first.begin()
      let old = try #require(try await first.instructions(fixture.poll()).assignment).attempt
      let second = fixture.connection(token)
      try await second.begin()
      #expect(try await fixture.state(job) == .queued)
      await expectRefusal(.replacedSession) { _ = try await first.mayStart(old) }
      await expectRefusal(.replacedSession) { _ = try await first.instructions(fixture.poll()) }

      let attempt = try await start(fixture, second)
      #expect(attempt.number == 2)
      // The same session again changes nothing.
      try await second.begin()
      #expect(try await second.mayStart(attempt))
      let third = fixture.connection(token)
      try await third.begin()
      guard case .finished(let ending) = try await fixture.state(job) else {
        Issue.record("The job is not finished")
        return
      }
      #expect(ending.conclusion.outcome == .infrastructureError)
      #expect(ending.isAbandoned)
    }
  }

  @Test("After a restart of the coordinator, a running job goes on")
  func coordinatorRestart() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let (credential, token) = try await fixture.credentials.issue(
        .runner(RunnerID()), name: MachineName("Runner")!)
      let runner = fixture.connection(token)
      await expectRefusal(.unknownSession) {
        _ = try await runner.instructions(fixture.poll())
      }
      try await runner.begin()
      let attempt = try await start(fixture, runner)

      guard case .runner(let id) = credential.role else { return }
      let desk = RunnerDesk(
        store: fixture.store, configuration: RunnerFixture.configuration,
        logger: Logger(label: "test"), now: fixture.now, uptime: fixture.uptime, pairedClients: nil)
      await #expect(throws: APIError(.unknownSession)) {
        try await desk.instructions(for: id, session: runner.session, poll: fixture.poll())
      }
      // The runner gets time to notice the restart.
      fixture.advance(by: 59)
      await desk.checkTimes()
      await desk.begin(runner.session, of: id, RunnerGreeting(active: [attempt]))
      let active = [RunnerPoll.ActiveAttempt(attempt, isStopping: false)]
      let instructions = try await desk.instructions(
        for: id, session: runner.session, poll: fixture.poll(active, .leased))
      #expect(instructions.isEmpty)
      guard case .running = try await fixture.state(job) else {
        Issue.record("The job was lost")
        return
      }
      // One that never comes back is lost.
      let third = RunnerDesk(
        store: fixture.store, configuration: RunnerFixture.configuration,
        logger: Logger(label: "test"), now: fixture.now, uptime: fixture.uptime, pairedClients: nil)
      fixture.advance(by: 61)
      await third.checkTimes()
      guard case .finished = try await fixture.state(job) else {
        Issue.record("The job goes on without a runner")
        return
      }
    }
  }

  @Test("A runner that forgot a running job has lost it")
  func forgottenJob() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      _ = try await start(fixture, runner)
      _ = try await runner.instructions(fixture.poll())
      guard case .finished(let ending) = try await fixture.state(job) else {
        Issue.record("The job is not finished")
        return
      }
      #expect(ending.isAbandoned)
    }
  }

  @Test("A runner that is silent for too long loses its job, and may report late")
  func silence() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      fixture.advance(by: 59)
      await fixture.desk.checkTimes()
      guard case .running = try await fixture.state(job) else {
        Issue.record("The job ended too early")
        return
      }
      fixture.advance(by: 2)
      await fixture.desk.checkTimes()
      guard case .finished(let ending) = try await fixture.state(job) else {
        Issue.record("The job is not finished")
        return
      }
      #expect(ending.mayStillBeRunning)
      // It learns about this, stops, and sends what it has.
      let active = [RunnerPoll.ActiveAttempt(attempt, isStopping: false)]
      #expect(
        try await runner.instructions(fixture.poll(active, .leased))
          == RunnerInstructions(abandoned: [attempt]))
      await expectRefusal(.staleAttempt) {
        try await runner.conclude(attempt, JobConclusion(.passed))
      }
      try await runner.send(Self.report, of: attempt)
      try await runner.end(attempt)
      try await runner.end(attempt)
      guard case .finished(let late) = try await fixture.state(job) else { return }
      #expect(late.conclusion.outcome == .infrastructureError)
      #expect(!late.mayStillBeRunning)
      _ = try await fixture.store.report(of: job, client: fixture.client)
      await expectRefusal(.unknownJob) { try await runner.send(Self.report, of: attempt) }
    }
  }

  @Test("A job ends if it waits or runs for too long")
  func timeLimits() async throws {
    try await withFixture { fixture in
      let waiting = try await fixture.submit(model: "iPhone17,1", limits: .init(queue: 100))
      let job = try await fixture.submit(limits: .init(run: 20))
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      let active = [RunnerPoll.ActiveAttempt(attempt, isStopping: false)]
      // 20 to run, 50 to clean up, and 10 more.
      for (seconds, isRunning) in [(40.0, true), (39, true), (2, false)] {
        fixture.advance(by: seconds)
        _ = try await runner.instructions(fixture.poll(active, .leased))
        await fixture.desk.checkTimes()
        let state = try await fixture.state(job)
        if case .running = state { #expect(isRunning) } else { #expect(!isRunning) }
      }
      #expect(try await fixture.state(waiting) == .queued)
      fixture.advance(by: 20)
      await fixture.desk.checkTimes()
      guard case .finished(let ending) = try await fixture.state(waiting) else {
        Issue.record("The job still waits")
        return
      }
      #expect(ending.conclusion.outcome == .timedOut)
    }
  }

  @Test("Only the runner of an attempt can use it, and only with the token of a runner")
  func access() async throws {
    try await withFixture { fixture in
      _ = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      let other = try await fixture.runner()
      try await other.begin()
      await expectRefusal(.unknownJob) {
        _ = try await other.manifest(attempt, id: fixture.artifact)
      }
      await expectRefusal(.unknownJob) { try await other.send(Self.report, of: attempt) }
      await expectRefusal(.staleAttempt) { _ = try await other.mayStart(attempt) }
      await expectRefusal(.staleAttempt) { try await other.end(attempt) }
      let (_, client) = try await fixture.credentials.issue(
        .client(fixture.client), name: MachineName("Mac")!)
      await expectRefusal(.forbidden) { try await fixture.connection(client).begin() }
      await expectRefusal(.unauthorized) { try await fixture.connection(Secret()).begin() }
    }
  }

  @Test("Results have limits, and disappear with their job")
  func resultLimits() async throws {
    var limits = StoreFixture.limits
    limits.reportBytes = 1000
    limits.logBytes = 1000
    limits.client.jobs = 1
    try await withFixture(limits: limits) { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      await expectRefusal(.limitReached) {
        try await runner.send(log: Data(repeating: 0, count: 1001), of: attempt)
      }
      let long = TestReport(cases: Array(repeating: Self.report.cases[0], count: 100))
      await expectRefusal(.limitReached) { try await runner.send(long, of: attempt) }
      await #expect(throws: StoreError.noResults) {
        try await fixture.store.log(of: job, client: fixture.client)
      }
      try await runner.send(log: Data(repeating: 0, count: 1000), of: attempt)
      try await runner.conclude(attempt, JobConclusion(.testsFailed))
      try await runner.end(attempt)
      let results = fixture.root.appending(path: "store/results").path()
      #expect(try FileManager.default.contentsOfDirectory(atPath: results) == ["\(job).log"])
      // The new job replaces the old one.
      _ = try await fixture.submit()
      #expect(try FileManager.default.contentsOfDirectory(atPath: results).isEmpty)
    }
  }

  @Test("A log that is still arriving counts as used space")
  func reservedSpace() async throws {
    try await withFixture { fixture in
      _ = try await fixture.submit()
      let runner = RunnerID()
      let free = NIOLockedValueBox(Int64.max)
      let store = try Store(
        directory: fixture.root.appending(path: "small"), limits: StoreFixture.limits,
        now: fixture.now, freeBytes: { 1500 + StoreFixture.block * 4 })
      _ = try await RunnerFixture.upload(to: store, fixture.client)
      var attempts: [AttemptReference] = []
      for _ in 0..<2 {
        let job = try await store.submit(
          JobRequest(work: .iOSDeviceTests(artifact: fixture.artifact, deviceRequirements: [:])),
          from: fixture.client)
        _ = try await store.update(job.id) {
          try $0.assign(to: runner, placement: .device(DeviceID()))
        }
        attempts.append(AttemptReference(job: job.id, number: 1))
      }
      let (attempt, second) = (attempts[0], attempts[1])
      let size = StoreFixture.block * 3
      let (body, continuation) = AsyncStream<Data>.makeStream()
      let first = Task {
        try await store.saveLog(size: size, of: attempt, from: runner, body: body)
      }
      try await Task.sleep(for: .milliseconds(100))
      await #expect(throws: StoreError.limitReached(.freeSpace)) {
        try await store.saveLog(
          size: size, of: second, from: runner, body: AsyncStream<Data> { _ in })
      }
      continuation.finish()
      await #expect(throws: StoreError.sizeMismatch) { try await first.value }
      try await store.saveReport(Self.report, of: attempt, from: runner)
      let full = try Store(
        directory: fixture.root.appending(path: "full"), limits: StoreFixture.limits,
        now: fixture.now, freeBytes: { free.withLockedValue { $0 } })
      _ = try await RunnerFixture.upload(to: full, fixture.client)
      let other = try await full.submit(
        JobRequest(work: .iOSDeviceTests(artifact: fixture.artifact, deviceRequirements: [:])),
        from: fixture.client)
      _ = try await full.update(other.id) {
        try $0.assign(to: runner, placement: .device(fixture.device))
      }
      free.withLockedValue { $0 = 1000 }
      await #expect(throws: StoreError.limitReached(.freeSpace)) {
        try await full.saveReport(
          Self.report, of: AttemptReference(job: other.id, number: 1), from: runner)
      }
    }
  }

  // MARK: Rules that a review found untested

  @Test("A newer question ends an older one")
  func newerQuestion() async throws {
    try await withFixture(waitingTime: .seconds(50)) { fixture in
      let runner = try await fixture.runner()
      try await runner.begin()
      async let old = runner.instructions(fixture.poll())
      try await Task.sleep(for: .milliseconds(200))
      let new = Task { try await runner.instructions(fixture.poll()) }
      #expect(try await old.isEmpty)
      new.cancel()
      _ = await new.result
    }
  }

  @Test("After the conclusion, a lost or cancelled job needs no instructions")
  func afterConclusion() async throws {
    try await withFixture { fixture in
      let runner = try await fixture.runner()
      try await runner.begin()
      let first = try await fixture.submit()
      let attempt = try #require(try await runner.instructions(fixture.poll()).assignment).attempt
      let active = [RunnerPoll.ActiveAttempt(attempt, isStopping: false)]
      _ = try await fixture.store.cancel(first, of: fixture.client)
      try await runner.conclude(attempt, JobConclusion(.cancelled))
      #expect(try await runner.instructions(fixture.poll(active, .leased)).isEmpty)
      try await runner.end(attempt)
      // The answer to `end` got lost, so the runner still lists it.
      #expect(try await runner.instructions(fixture.poll(active, .leased)).isEmpty)

      // It failed before the start, and then the runner forgot it.
      let second = try await fixture.submit()
      let failed = try #require(try await runner.instructions(fixture.poll()).assignment).attempt
      try await runner.conclude(failed, JobConclusion(.infrastructureError, reason: "No space"))
      _ = try await runner.instructions(fixture.poll([], .leased))
      guard case .finished(let ending) = try await fixture.state(second) else {
        Issue.record("The job is not finished")
        return
      }
      #expect(ending.conclusion.reason == "No space")
      #expect(ending.isAbandoned)
    }
  }

  @Test("A job whose preparation takes too long ends")
  func slowPreparation() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try #require(try await runner.instructions(fixture.poll()).assignment).attempt
      let active = [RunnerPoll.ActiveAttempt(attempt, isStopping: false)]
      // 100 to prepare, 50 to clean up, and 10 more.
      for (seconds, isActive) in [(55.0, true), (55, true), (49, true), (2, false)] {
        fixture.advance(by: seconds)
        _ = try await runner.instructions(fixture.poll(active, .leased))
        await fixture.desk.checkTimes()
        if case .assigned = try await fixture.state(job) {
          #expect(isActive)
        } else {
          #expect(!isActive)
        }
      }
    }
  }

  @Test("A device that still works on a job without a future gets no other one")
  func busyWithAbandonedJob() async throws {
    try await withFixture { fixture in
      _ = try await fixture.submit()
      let next = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      fixture.advance(by: 61)
      await fixture.desk.checkTimes()
      for isStopping in [false, true] {
        let active = [RunnerPoll.ActiveAttempt(attempt, isStopping: isStopping)]
        #expect(try await runner.instructions(fixture.poll(active)).assignment == nil)
      }
      #expect(try await runner.instructions(fixture.poll()).assignment?.attempt.job == next)
    }
  }

  @Test("A device stays busy while the runner lists an attempt that went back to the queue")
  func busyWithRequeuedJob() async throws {
    try await withFixture { fixture in
      _ = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try #require(try await runner.instructions(fixture.poll()).assignment).attempt
      fixture.advance(by: 61)
      await fixture.desk.checkTimes()
      let answer = try await runner.instructions(
        fixture.poll([.init(attempt, isStopping: false)]))
      #expect(answer.abandoned == [attempt])
      #expect(answer.assignment == nil)
      #expect(try await runner.instructions(fixture.poll()).assignment?.attempt.number == 2)
    }
  }

  /// A group of this user that new files do not get by themselves.
  private static let otherGroup: gid_t? = {
    if geteuid() == 0 { return 12345 }
    var groups = [gid_t](repeating: 0, count: 1024)
    let count = Int(getgroups(Int32(groups.count), &groups))
    return groups.prefix(max(count, 0)).first { $0 != getegid() }
  }()

  @Test(
    "The socket belongs to the group of its directory",
    .enabled(if: otherGroup != nil, "This user has only one group"))
  func socketGroup() async throws {
    try await withFixture { fixture in
      let group = try #require(Self.otherGroup)
      let directory = fixture.root.appending(path: "shared")
      try RunnerService.prepare(directory)
      #expect(chown(directory.path(), uid_t.max, group) == 0)
      let service = RunnerService(
        directory: directory, store: fixture.store, desk: fixture.desk,
        credentials: fixture.credentials, limits: StoreFixture.limits,
        logger: Logger(label: "test"))
      let task = Task { try await service.run() }
      let path = RunnerService.socket(in: directory)
      func attribute(_ key: FileAttributeKey) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[key]) as? Int
      }
      while attribute(.posixPermissions) != 0o660 { try await Task.sleep(for: .milliseconds(5)) }
      #expect(attribute(.groupOwnerAccountID) == Int(group))
      task.cancel()
      _ = await task.result
    }
  }

  @Test("A job that the runner did not take goes back to the queue if its device has changed")
  func refusedAssignment() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try #require(try await runner.instructions(fixture.poll()).assignment).attempt
      // An answer that got lost is given again.
      #expect(try await runner.instructions(fixture.poll()).assignment?.attempt == attempt)
      let poll = fixture.poll([], .unavailable(reason: "Locked"))
      #expect(try await runner.instructions(poll).assignment == nil)
      #expect(try await fixture.state(job) == .queued)
      #expect(try await runner.instructions(fixture.poll()).assignment?.attempt.number == 2)
    }
  }

  @Test("Every attempt that went back to the queue keeps its device busy, not only the last one")
  func busyWithTwoRequeuedAttempts() async throws {
    try await withFixture { fixture in
      _ = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      var active: [RunnerPoll.ActiveAttempt] = []
      for device in [fixture.device, DeviceID()] {
        let attempt = try #require(
          try await runner.instructions(fixture.poll(active, device: device)).assignment
        ).attempt
        active.append(.init(attempt, isStopping: false))
        fixture.advance(by: 61)
        await fixture.desk.checkTimes()
      }
      #expect(try await runner.instructions(fixture.poll(active)).assignment == nil)
    }
  }

  @Test("A job that cannot be ended because of the disk is reported once")
  func failingEnd() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let messages = NIOLockedValueBox(0)
      let now = fixture.now
      let desk = RunnerDesk(
        store: fixture.store, configuration: RunnerFixture.configuration,
        logger: Logger(label: "test") { _ in CountingLog(count: messages) },
        now: { now() + 2000 }, uptime: fixture.uptime, pairedClients: nil)
      let jobs = fixture.root.appending(path: "store/jobs")
      let away = fixture.root.appending(path: "away")
      try FileManager.default.moveItem(at: jobs, to: away)
      for _ in 0..<5 { await desk.checkTimes() }
      #expect(messages.withLockedValue { $0 } == 1)
      try FileManager.default.moveItem(at: away, to: jobs)
      await desk.checkTimes()
      #expect(try await fixture.state(job) != .queued)
    }
  }

  @Test("If a job cannot be assigned, the rest of the answer still arrives, with one message")
  func failingDisk() async throws {
    try await withFixture { fixture in
      let abandoned = try await fixture.submit()
      _ = try await fixture.submit()
      let messages = NIOLockedValueBox(0)
      let desk = RunnerDesk(
        store: fixture.store, configuration: RunnerFixture.configuration,
        logger: Logger(label: "test") { _ in CountingLog(count: messages) }, pairedClients: nil)
      let (runner, session) = (RunnerID(), RunnerSessionID())
      await desk.begin(session, of: runner, .init(active: []))
      // Moved instead of protected, because root can write everywhere.
      let jobs = fixture.root.appending(path: "store/jobs")
      let away = fixture.root.appending(path: "away")
      try FileManager.default.moveItem(at: jobs, to: away)
      let empty = try await desk.instructions(for: runner, session: session, poll: fixture.poll())
      #expect(empty.isEmpty)
      #expect(messages.withLockedValue { $0 } == 1)
      let unknown = AttemptReference(job: abandoned, number: 1)
      let answer = try await desk.instructions(
        for: runner, session: session, poll: fixture.poll([.init(unknown, isStopping: false)]))
      #expect(answer.abandoned == [unknown])
      try FileManager.default.moveItem(at: away, to: jobs)
      let assignment = try await desk.instructions(
        for: runner, session: session, poll: fixture.poll()
      ).assignment
      #expect(assignment != nil)
    }
  }

  @Test("A runner that loses its token during a question gets no job")
  func revocationBeforeAssignment() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let (runner, session) = (RunnerID(), RunnerSessionID())
      await fixture.desk.begin(session, of: runner, .init(active: []))
      // Valid when the question arrives, and revoked before the assignment.
      let checks = NIOLockedValueBox(0)
      let answer = try await fixture.desk.instructions(
        for: runner, session: session, poll: fixture.poll(),
        isConnected: {
          checks.withLockedValue {
            $0 += 1
            return $0 == 1
          }
        })
      #expect(answer.isEmpty)
      #expect(try await fixture.state(job) == .queued)
    }
  }

  @Test("The time with a runner does not count as waiting")
  func requeuedJob() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit(limits: .init(queue: 30))
      let runner = try await fixture.runner()
      try await runner.begin()
      _ = try await runner.instructions(fixture.poll())
      fixture.advance(by: 61)
      await fixture.desk.checkTimes()
      #expect(try await fixture.state(job) == .queued)
      fixture.advance(by: 29)
      await fixture.desk.checkTimes()
      #expect(try await fixture.state(job) == .queued)
      fixture.advance(by: 2)
      await fixture.desk.checkTimes()
      guard case .finished = try await fixture.state(job) else {
        Issue.record("The job still waits")
        return
      }
    }
  }

  @Test("A new date on the PC does not change who is alive")
  func changedDate() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      _ = try await start(fixture, runner)
      fixture.changeDate(by: 100)
      await fixture.desk.checkTimes()
      guard case .running = try await fixture.state(job) else {
        Issue.record("The job was lost")
        return
      }
      fixture.changeDate(by: -3600)
      fixture.advance(by: 61)
      await fixture.desk.checkTimes()
      guard case .finished = try await fixture.state(job) else {
        Issue.record("The runner still counts as alive")
        return
      }
    }
  }

  @Test("A runner whose token is revoked gets nothing more")
  func revocation() async throws {
    try await withFixture(waitingTime: .seconds(50)) { fixture in
      let (credential, token) = try await fixture.credentials.issue(
        .runner(RunnerID()), name: MachineName("Runner")!)
      let runner = fixture.connection(token)
      try await runner.begin()
      let poll = Task { try await runner.instructions(fixture.poll()) }
      try await Task.sleep(for: .milliseconds(100))
      try await fixture.credentials.revoke(credential.id)
      let job = try await fixture.submit()
      await #expect(throws: RunnerConnection.Failure.self) { try await poll.value }
      try await Task.sleep(for: .milliseconds(100))
      #expect(try await fixture.state(job) == .queued)
    }
  }

  @Test("Jobs of a client whose token is revoked do not run")
  func revokedClient() async throws {
    try await withFixture { fixture in
      let client = fixture.client
      let (credential, _) = try await fixture.credentials.issue(
        .client(client), name: MachineName("Mac")!)
      let desk = RunnerDesk(
        store: fixture.store, configuration: RunnerFixture.configuration,
        logger: Logger(label: "test"), now: fixture.now, uptime: fixture.uptime,
        pairedClients: { [credentials = fixture.credentials] in await credentials.clients() })
      let (runner, session) = (RunnerID(), RunnerSessionID())
      await desk.begin(session, of: runner, RunnerGreeting(active: []))
      let running = try await fixture.submit()
      let waiting = try await fixture.submit()
      let instructions = try await desk.instructions(
        for: runner, session: session, poll: fixture.poll())
      let attempt = try #require(instructions.assignment).attempt
      #expect(attempt.job == running)
      await desk.checkTimes()
      #expect(try await fixture.state(waiting) == .queued)

      try await fixture.credentials.revoke(credential.id)
      // Before the next check too, for example right after a start.
      let other = DeviceID()
      let active = [RunnerPoll.ActiveAttempt(attempt, isStopping: false)]
      #expect(
        try await desk.instructions(
          for: runner, session: session, poll: fixture.poll(active, device: other)
        ).isEmpty)
      await desk.checkTimes()
      guard case .finished(let ending) = try await fixture.state(waiting) else {
        Issue.record("The job still waits")
        return
      }
      #expect(ending.conclusion.outcome == .cancelled)
      #expect(
        try await desk.instructions(
          for: runner, session: session, poll: fixture.poll(active, .leased)
        ).cancelled == [attempt])
    }
  }

  @Test("A late report never replaces an earlier one")
  func lateReport() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      try await runner.send(Self.report, of: attempt)
      try await runner.send(log: Data("early".utf8), of: attempt)
      fixture.advance(by: 61)
      await fixture.desk.checkTimes()
      try await runner.send(TestReport(cases: []), of: attempt)
      try await runner.send(log: Data("late".utf8), of: attempt)
      let file = try await fixture.store.report(of: job, client: fixture.client)
      let data = try #require(try file.handle.readToEnd())
      #expect(try APICoding.decode(TestReport.self, from: data) == Self.report)
      let log = try await fixture.store.log(of: job, client: fixture.client)
      #expect(try log.handle.readToEnd() == Data("early".utf8))
    }
  }

  @Test("A log that arrives after the end of its job is not kept")
  func logAfterEnd() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let (credential, token) = try await fixture.credentials.issue(
        .runner(RunnerID()), name: MachineName("Runner")!)
      guard case .runner(let id) = credential.role else { return }
      let runner = fixture.connection(token)
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      let (body, continuation) = AsyncStream<Data>.makeStream()
      let store = fixture.store
      let upload = Task { try await store.saveLog(size: 4, of: attempt, from: id, body: body) }
      try await Task.sleep(for: .milliseconds(50))
      try await runner.conclude(attempt, JobConclusion(.passed))
      try await runner.end(attempt)
      continuation.yield(Data("text".utf8))
      continuation.finish()
      await #expect(throws: StoreError.unknownJob) { try await upload.value }
      await #expect(throws: StoreError.noResults) {
        try await store.log(of: job, client: fixture.client)
      }
    }
  }

  @Test("A damaged file of an artifact is noticed, and nothing of it stays")
  func damagedFile() async throws {
    try await withFixture { fixture in
      _ = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      let file = try #require(
        try await runner.manifest(attempt, id: fixture.artifact).files.first)
      let stored = fixture.root.appending(
        path: "store/clients/\(fixture.client)/files/\(file.sha256)")
      let content = try Data(contentsOf: stored)
      let url = fixture.root.appending(path: "download")
      for damaged in [Data(content.reversed()), content.dropLast()] {
        try damaged.write(to: stored)
        await #expect(throws: (any Error).self) {
          try await runner.download(file, of: attempt, to: url)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path()))
      }
      try content.write(to: stored)
      try await runner.download(file, of: attempt, to: url)
    }
  }

  @Test("A runner sends its token only to the socket of the right user")
  func socketOwner() async throws {
    try await withFixture { fixture in
      let directory = fixture.root.appending(path: "runners")
      let other = RunnerConnection(directory: directory, token: Secret(), owner: geteuid() + 1)
      await #expect(
        throws: RunnerConnection.Failure.untrusted("It belongs to another user")
      ) { try await other.begin() }
      let runner = try await fixture.runner()
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o770], ofItemAtPath: directory.path())
      let error = await #expect(throws: RunnerConnection.Failure.self) { try await runner.begin() }
      guard case .untrusted = error else {
        Issue.record("Unexpected \(String(describing: error))")
        return
      }
      #expect(error?.isTemporary == false)
    }
  }

  @Test("Clients take turns")
  func turns() async throws {
    try await withFixture { fixture in
      var expected = [try await fixture.submit(), try await fixture.submit()]
      let other = ClientID()
      let artifact = try await RunnerFixture.upload(to: fixture.store, other)
      fixture.advance(by: 1)
      let job = try await fixture.store.submit(
        JobRequest(work: .iOSDeviceTests(artifact: artifact, deviceRequirements: [:])), from: other)
      expected.insert(job.id, at: 1)
      let runner = try await fixture.runner()
      try await runner.begin()
      for id in expected {
        let attempt = try await start(fixture, runner)
        #expect(attempt.job == id)
        try await runner.conclude(attempt, JobConclusion(.passed))
        try await runner.end(attempt)
      }
    }
  }

  @Test("The next attempt does not inherit the results of the last one")
  func resultsOfLostAttempt() async throws {
    try await withFixture { fixture in
      let job = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try #require(try await runner.instructions(fixture.poll()).assignment).attempt
      try await runner.send(log: Data("first".utf8), of: attempt)
      fixture.advance(by: 61)
      await fixture.desk.checkTimes()
      #expect(try await fixture.state(job) == .queued)
      await #expect(throws: StoreError.noResults) {
        try await fixture.store.log(of: job, client: fixture.client)
      }
    }
  }

  @Test("A runner that was given up can report for an hour, and reads nothing more")
  func accessAfterEnd() async throws {
    try await withFixture { fixture in
      _ = try await fixture.submit()
      let runner = try await fixture.runner()
      try await runner.begin()
      let attempt = try await start(fixture, runner)
      fixture.advance(by: 61)
      await fixture.desk.checkTimes()
      await expectRefusal(.unknownJob) {
        _ = try await runner.manifest(attempt, id: fixture.artifact)
      }
      fixture.advance(by: 59 * 60)
      try await runner.send(Self.report, of: attempt)
      fixture.advance(by: 2 * 60)
      await expectRefusal(.unknownJob) { try await runner.send(log: Data(), of: attempt) }
    }
  }

  @Test("Only the newest logs are kept, and one arrives at a time")
  func logCount() async throws {
    var limits = StoreFixture.limits
    limits.client.logs = 2
    try await withFixture(limits: limits) { fixture in
      let (credential, token) = try await fixture.credentials.issue(
        .runner(RunnerID()), name: MachineName("Runner")!)
      guard case .runner(let id) = credential.role else { return }
      let runner = fixture.connection(token)
      try await runner.begin()
      var jobs: [JobID] = []
      for _ in 0..<3 {
        jobs.append(try await fixture.submit())
        let attempt = try await start(fixture, runner)
        let waiting = Task { [store = fixture.store] in
          try await store.saveLog(size: 1, of: attempt, from: id, body: AsyncStream<Data> { _ in })
        }
        try await Task.sleep(for: .milliseconds(50))
        await expectRefusal(.limitReached) { try await runner.send(log: Data(), of: attempt) }
        waiting.cancel()
        _ = await waiting.result
        try await runner.send(log: Data("text".utf8), of: attempt)
        try await runner.send(Self.report, of: attempt)
        try await runner.conclude(attempt, JobConclusion(.passed))
        try await runner.end(attempt)
        fixture.advance(by: 1)
      }
      await #expect(throws: StoreError.noResults) {
        try await fixture.store.log(of: jobs[0], client: fixture.client)
      }
      for job in jobs { _ = try await fixture.store.report(of: job, client: fixture.client) }
      for job in jobs[1...] { _ = try await fixture.store.log(of: job, client: fixture.client) }
    }
  }

  @Test("A late log of an old job does not replace the one of a newer job")
  func lateLog() async throws {
    var limits = StoreFixture.limits
    limits.client.logs = 1
    try await withFixture(limits: limits) { fixture in
      let runner = try await fixture.runner()
      try await runner.begin()
      let old = try await fixture.submit()
      let late = try await start(fixture, runner)
      fixture.advance(by: 61)
      await fixture.desk.checkTimes()
      let new = try await fixture.submit()
      let attempt = try await start(fixture, runner)
      try await runner.send(log: Data("new".utf8), of: attempt)
      try await runner.conclude(attempt, JobConclusion(.passed))
      try await runner.end(attempt)
      try await runner.send(log: Data("late".utf8), of: late)
      _ = try await fixture.store.log(of: new, client: fixture.client)
      await #expect(throws: StoreError.noResults) {
        try await fixture.store.log(of: old, client: fixture.client)
      }
    }
  }

  @Test("Results without a job are deleted at the start")
  func orphans() async throws {
    let fixture = StoreFixture()
    _ = try fixture.open()
    let file = fixture.url("results/\(JobID()).log")
    try Data().write(to: file)
    _ = try fixture.open()
    #expect(!FileManager.default.fileExists(atPath: file.path()))
  }

  @Test("The directory of the socket is useful for its group, and nobody else can use it")
  func directory() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "runners-\(UUID())")
    defer { try? FileManager.default.removeItem(at: url) }
    try RunnerService.prepare(url)
    try RunnerService.prepare(url)
    #expect(try FileManager.default.contentsOfDirectory(atPath: url.path()).isEmpty)
    for mode in [0o770, 0o755, 0o751, 0o710, 0o740] {
      try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path())
      #expect(throws: Coordinator.Failure.unsafeRunnerDirectory(url.path())) {
        try RunnerService.prepare(url)
      }
    }
  }
}

private struct CountingLog: LogHandler {
  let count: NIOLockedValueBox<Int>
  var metadata: Logger.Metadata = [:]
  var logLevel = Logger.Level.error

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) { count.withLockedValue { $0 += 1 } }
}
