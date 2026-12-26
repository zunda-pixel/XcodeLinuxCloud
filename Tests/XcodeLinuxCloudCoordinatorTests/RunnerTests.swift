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
  private let service: Task<Void, any Error>

  static var configuration: RunnerDesk.Configuration {
    .init(
      limits: TimeLimits(queue: 1000, preparation: 100, run: 200, cleanup: 50), margin: 10,
      patience: 60, waitingTime: .milliseconds(400), pause: .milliseconds(20))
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
    desk = RunnerDesk(store: store, configuration: configuration, logger: logger, now: now)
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

  func advance(by seconds: TimeInterval) { clock.withLockedValue { $0 += seconds } }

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
    _ availability: DeviceCapabilities.Availability = .available
  ) -> RunnerPoll {
    RunnerPoll(
      capabilities: .init(
        host: [:],
        devices: [
          .init(
            id: device,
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
  func withFixture(
    limits: StoreLimits = StoreFixture.limits,
    _ test: (RunnerFixture) async throws -> Void
  ) async throws {
    let fixture = try await RunnerFixture(limits: limits)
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
        logger: Logger(label: "test"), now: fixture.now)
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
        logger: Logger(label: "test"), now: fixture.now)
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
      let store = try Store(
        directory: fixture.root.appending(path: "small"), limits: StoreFixture.limits,
        now: fixture.now, freeBytes: { 1500 + StoreFixture.block * 4 })
      _ = try await RunnerFixture.upload(to: store, fixture.client)
      let job = try await store.submit(
        JobRequest(work: .iOSDeviceTests(artifact: fixture.artifact, deviceRequirements: [:])),
        from: fixture.client)
      _ = try await store.update(job.id) {
        try $0.assign(to: runner, placement: .device(fixture.device))
      }
      let attempt = AttemptReference(job: job.id, number: 1)
      let size = StoreFixture.block * 3
      let (body, continuation) = AsyncStream<Data>.makeStream()
      let first = Task {
        try await store.saveLog(size: size, of: attempt, from: runner, body: body)
      }
      try await Task.sleep(for: .milliseconds(100))
      await #expect(throws: StoreError.limitReached(.freeSpace)) {
        try await store.saveLog(
          size: size, of: attempt, from: runner, body: AsyncStream<Data> { _ in })
      }
      continuation.finish()
      await #expect(throws: StoreError.sizeMismatch) { try await first.value }
      try await store.saveReport(Self.report, of: attempt, from: runner)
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

  @Test("Others must not be able to change the directory of the socket")
  func directory() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "runners-\(UUID())")
    defer { try? FileManager.default.removeItem(at: url) }
    try RunnerService.prepare(url)
    try RunnerService.prepare(url)
    for mode in [0o770, 0o755, 0o751] {
      try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path())
      #expect(throws: Coordinator.Failure.unsafeRunnerDirectory(url.path())) {
        try RunnerService.prepare(url)
      }
    }
  }
}
