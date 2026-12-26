import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOFoundationCompat
import XcodeLinuxCloudCore

/// A request from a runner. A route with this context cannot forget to check the role.
struct RunnerRequestContext: ChildRequestContext {
  var coreContext: CoreRequestContextStorage
  let runner: RunnerID
  let channel: any Channel

  init(context: CoordinatorRequestContext) throws {
    guard case .runner(let runner) = context.credential?.role else { throw APIError(.forbidden) }
    coreContext = context.coreContext
    channel = context.channel
    self.runner = runner
  }
}

/// What a runner can do (ADR-0009). The runner always comes from the token.
struct RunnerAPI: Sendable {
  let store: Store
  let desk: RunnerDesk
  let limits: StoreLimits
  /// Whether somebody with a valid token still waits for an answer on this channel.
  let isConnected: @Sendable (any Channel) -> Bool

  private static let maximumPoll = 256 << 10
  private static let bodyTime = Duration.seconds(60)

  func addRoutes(to group: RouterGroup<RunnerRequestContext>) {
    group.put("sessions/{session}", use: begin)
    let session = group.group("sessions/{session}")
    session.post("poll", use: poll)
    let attempt = session.group("jobs/{job}/attempts/{attempt}")
    attempt.get("manifest", use: manifest)
    attempt.get("files/{digest}", use: file)
    attempt.post("start", use: start)
    attempt.put("conclusion", use: conclude)
    attempt.put("report", use: saveReport)
    attempt.put("log", use: saveLog)
    attempt.post("end", use: end)
  }

  // MARK: Instructions

  @Sendable
  private func begin(
    _ request: Request, _ context: RunnerRequestContext
  ) async throws -> Response {
    let greeting = try await decode(RunnerGreeting.self, from: request, upTo: Self.maximumPoll)
    await desk.begin(try context.session(), of: context.runner, greeting)
    return Response(status: .noContent)
  }

  @Sendable
  private func poll(
    _ request: Request, _ context: RunnerRequestContext
  ) async throws -> Response {
    let poll = try await decode(RunnerPoll.self, from: request, upTo: Self.maximumPoll)
    guard poll.active.count <= 100, poll.capabilities.devices.count <= 100 else {
      throw APIError(.malformedRequest)
    }
    let channel = context.channel
    return try .json(
      await desk.instructions(
        for: context.runner, session: try context.session(), poll: poll,
        isConnected: { [isConnected] in isConnected(channel) }))
  }

  // MARK: Artifacts

  @Sendable
  private func manifest(
    _ request: Request, _ context: RunnerRequestContext
  ) async throws -> Response {
    let job = try await job(context)
    return Response(
      status: .ok, headers: [.contentType: "application/json"],
      body: .init(byteBuffer: ByteBuffer(bytes: try await store.manifestData(job.artifact))))
  }

  @Sendable
  private func file(
    _ request: Request, _ context: RunnerRequestContext
  ) async throws -> Response {
    let job = try await job(context)
    guard let digest = ContentDigest(hexadecimal: try context.parameters.require("digest")) else {
      throw APIError(.malformedRequest, detail: "The path needs a lowercase SHA-256 digest")
    }
    return .file(try await store.open(digest, in: job.artifact))
  }

  // MARK: Reports

  @Sendable
  private func start(
    _ request: Request, _ context: RunnerRequestContext
  ) async throws -> Response {
    let attempt = try await attempt(context)
    let runner = context.runner
    let decision = try await store.update(attempt.job) {
      try $0.requestStart(attempt: attempt.number, runner: runner)
    }
    return try .json(StartAnswer(mayStart: decision == .confirmed))
  }

  @Sendable
  private func conclude(
    _ request: Request, _ context: RunnerRequestContext
  ) async throws -> Response {
    let attempt = try await attempt(context)
    let conclusion = try await decode(JobConclusion.self, from: request, upTo: 16 << 10)
    guard (conclusion.reason?.utf8.count ?? 0) <= 4096 else { throw APIError(.malformedRequest) }
    let runner = context.runner
    try await store.update(attempt.job) {
      try $0.reportConclusion(conclusion, attempt: attempt.number, runner: runner)
    }
    return Response(status: .noContent)
  }

  @Sendable
  private func saveReport(
    _ request: Request, _ context: RunnerRequestContext
  ) async throws -> Response {
    let attempt = try await attempt(context)
    let report = try await decode(TestReport.self, from: request, upTo: limits.reportBytes)
    try await store.saveReport(report, of: attempt, from: context.runner)
    return Response(status: .noContent)
  }

  @Sendable
  private func saveLog(
    _ request: Request, _ context: RunnerRequestContext
  ) async throws -> Response {
    let attempt = try await attempt(context)
    guard let text = request.headers[.contentLength], let size = Int64(text), size >= 0 else {
      throw APIError(.malformedRequest, detail: "The request needs a Content-Length")
    }
    let body = request.body.map(\.readableBytesView)
    let result: Void? = try await withTimeout(Self.bodyTime) { [store] in
      try await store.saveLog(size: size, of: attempt, from: context.runner, body: body)
    }
    guard result != nil else { throw APIError(.tooSlow) }
    return Response(status: .noContent)
  }

  /// The runner has cleaned up. This is the last word about the attempt, also if the coordinator had
  /// given it up before.
  @Sendable
  private func end(
    _ request: Request, _ context: RunnerRequestContext
  ) async throws -> Response {
    let attempt = try await attempt(context)
    let runner = context.runner
    // Late results do not change the outcome. Their digest only recognizes a repeated report, and one
    // attempt has only one.
    let digest = ContentDigest(of: Data("\(attempt.job) \(attempt.number)".utf8))
    try await store.update(attempt.job) { job in
      if case .finished(let ending) = job.state, ending.isAbandoned {
        _ = try job.acceptLateReport(digest, attempt: attempt.number, runner: runner)
      } else {
        try job.finishCleanup(attempt: attempt.number, runner: runner)
      }
    }
    return Response(status: .noContent)
  }

  // MARK: Helpers

  /// The attempt in the path, after checking that the session is the current one.
  private func attempt(_ context: RunnerRequestContext) async throws -> AttemptReference {
    try await desk.check(try context.session(), of: context.runner)
    guard let job = UUID(uuidString: try context.parameters.require("job")),
      let number = Int(try context.parameters.require("attempt"))
    else { throw APIError(.unknownJob) }
    return AttemptReference(job: JobID(job), number: number)
  }

  /// The artifact of an attempt that is still going on.
  private func job(_ context: RunnerRequestContext) async throws -> StoredJob {
    let job = try await store.job(try await attempt(context), of: context.runner)
    guard !job.isFinished else { throw APIError(.unknownJob) }
    return job
  }

  private func decode<Value: Decodable & Sendable>(
    _ type: Value.Type, from request: Request, upTo size: Int
  ) async throws -> Value {
    let body = try await withTimeout(Self.bodyTime) {
      do { return try await request.body.collect(upTo: size) } catch is NIOTooManyBytesError {
        throw APIError(.limitReached, limit: .bodySize)
      }
    }
    guard let body else { throw APIError(.tooSlow) }
    do { return try APICoding.decode(type, from: Data(body.readableBytesView)) } catch {
      throw APIError(.malformedRequest)
    }
  }
}

extension RunnerRequestContext {
  fileprivate func session() throws -> RunnerSessionID {
    guard let uuid = UUID(uuidString: try parameters.require("session")) else {
      throw APIError(.unknownSession)
    }
    return RunnerSessionID(uuid)
  }
}

extension Response {
  /// Sends a file in parts, so that a large one does not have to fit in memory.
  static func file(_ file: OpenFile, type: String = "application/octet-stream") -> Response {
    Response(
      status: .ok,
      headers: [.contentType: type, .cacheControl: "no-store"],
      body: .init(contentLength: Int(file.size)) { writer in
        var writer = writer
        var remaining = Int(file.size)
        while remaining > 0 {
          let part = try file.handle.read(upToCount: min(remaining, 256 << 10)) ?? Data()
          // The file cannot become shorter, because nobody writes to it.
          guard !part.isEmpty else { throw APIError(.internalError) }
          remaining -= part.count
          try await writer.write(ByteBuffer(bytes: part))
        }
        try await writer.finish(nil)
      })
  }
}
