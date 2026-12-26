import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOFoundationCompat
import XcodeLinuxCloudCore

/// What a paired client can do.
///
/// The client always comes from the token, never from the request.
struct ClientAPI: Sendable {
  let store: Store
  let limits: StoreLimits
  let uploadTime: UploadTime
  /// A client sends these one after the other. The second slot is for one whose connection broke.
  private let slots = BodySlots(perClient: 2)

  init(store: Store, limits: StoreLimits, uploadTime: UploadTime) {
    self.store = store
    self.limits = limits
    self.uploadTime = uploadTime
  }

  func addRoutes(to group: RouterGroup<ClientRequestContext>) {
    group.put("files/{digest}", use: uploadFile)
    group.put("artifacts/{digest}", use: acceptManifest)
    group.post("jobs", use: submit)
    group.get("jobs", use: jobs)
    group.get("jobs/{job}", use: job)
    group.post("jobs/{job}/cancellation", use: cancel)
    group.get("jobs/{job}/report", use: report)
    group.get("jobs/{job}/log", use: log)
  }

  // MARK: Artifacts

  @Sendable
  private func uploadFile(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    let digest = try context.digest()
    // The store reserves the space before the first byte arrives.
    guard let text = request.headers[.contentLength], let size = Int64(text), size >= 0 else {
      throw APIError(.malformedRequest, detail: "The request needs a Content-Length")
    }
    // Before the calculation of the time, which an extreme size could overflow.
    guard size <= limits.manifest.fileBytes else {
      throw APIError(.limitReached, limit: .fileSize)
    }
    let body = request.body.map(\.readableBytesView)
    let result = try await withTimeout(uploadTime.limit(for: size)) { [store] in
      try await store.upload(digest, size: size, from: context.client, body: body)
    }
    switch result {
    case .stored: return Response(status: .created)
    case .alreadyStored: return Response(status: .ok)
    case nil: throw APIError(.tooSlow)
    }
  }

  @Sendable
  private func acceptManifest(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    let digest = try context.digest()
    try await slots.use(by: context.client) {
      let data = try await read(request, upTo: limits.manifest.manifestBytes)
      try await store.acceptManifest(data, id: digest, from: context.client)
    }
    return Response(status: .noContent)
  }

  /// Reads a small body completely.
  private func read(_ request: Request, upTo size: Int) async throws -> Data {
    let body = try await withTimeout(uploadTime.limit(for: Int64(size))) {
      do {
        return try await request.body.collect(upTo: size)
      } catch is NIOTooManyBytesError {
        throw APIError(.limitReached, limit: .bodySize)
      }
    }
    guard let body else { throw APIError(.tooSlow) }
    return Data(body.readableBytesView)
  }

  // MARK: Jobs

  @Sendable
  private func submit(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    let data = try await slots.use(by: context.client) {
      try await read(request, upTo: limits.jobRequestBytes)
    }
    guard let job = try? APICoding.decode(JobRequest.self, from: data) else {
      throw APIError(.malformedRequest, detail: "This is not a job")
    }
    let stored = try await store.submit(job, from: context.client)
    return try .json(JobStatus(stored), status: .created)
  }

  @Sendable
  private func jobs(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    try .json(await store.jobs(of: context.client).map { JobSummary(JobStatus($0)) })
  }

  @Sendable
  private func job(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    try .json(JobStatus(await store.job(try context.job(), of: context.client)))
  }

  @Sendable
  private func cancel(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    let decision = try await store.cancel(try context.job(), of: context.client)
    return try .json(JobCancellation(decision: decision))
  }

  // MARK: Results

  @Sendable
  private func report(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    let file = try await store.report(of: try context.job(), client: context.client)
    return .file(file, type: "application/json")
  }

  /// The tests can print anything, so this is not a text that a program may trust.
  @Sendable
  private func log(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    .file(try await store.log(of: try context.job(), client: context.client))
  }
}

/// How long an upload may take. This is a deadline and a minimum speed in one.
///
/// For a file, it depends on the announced size. For other bodies, it depends on the size limit.
public struct UploadTime: Hashable, Sendable {
  public let base: Duration
  public let bytesPerSecond: Int64

  public init(base: Duration, bytesPerSecond: Int64) {
    precondition(base > .zero && bytesPerSecond > 0)
    self.base = base
    self.bytesPerSecond = bytesPerSecond
  }

  func limit(for size: Int64) -> Duration {
    base + .seconds(Double(size) / Double(bytesPerSecond))
  }
}

extension ClientRequestContext {
  fileprivate func digest() throws -> ContentDigest {
    guard let digest = ContentDigest(hexadecimal: try parameters.require("digest")) else {
      throw APIError(.malformedRequest, detail: "The path needs a lowercase SHA-256 digest")
    }
    return digest
  }

  fileprivate func job() throws -> JobID {
    let text = try parameters.require("job")
    guard let uuid = UUID(uuidString: text), JobID(uuid).description == text else {
      throw APIError(.unknownJob)
    }
    return JobID(uuid)
  }
}

extension JobStatus {
  fileprivate init(_ stored: StoredJob) {
    self.init(job: stored.job, submittedAt: stored.submittedAt, finishedAt: stored.finishedAt)
  }
}
