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

  func addRoutes(to group: RouterGroup<ClientRequestContext>) {
    group.put("files/{digest}", use: uploadFile)
    group.put("artifacts/{digest}", use: acceptManifest)
    group.post("jobs", use: submit)
    group.get("jobs", use: jobs)
    group.get("jobs/{job}", use: job)
    group.post("jobs/{job}/cancellation", use: cancel)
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
    let body = request.body.map(\.readableBytesView)
    let result = try await withTimeout(uploadTime.limit(for: size)) { [store] in
      try await store.upload(digest, size: size, from: context.client, body: body)
    }
    switch result {
    case .stored: return Response(status: .created)
    case .alreadyStored:
      // The client may still be sending the content. Nobody needs it.
      return Response(status: .ok, headers: [.connection: "close"])
    case nil: throw APIError(.tooSlow)
    }
  }

  @Sendable
  private func acceptManifest(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    let digest = try context.digest()
    let data = try await read(request, upTo: limits.manifest.manifestBytes)
    try await store.acceptManifest(data, id: digest, from: context.client)
    return Response(status: .noContent)
  }

  /// Reads a small body completely.
  private func read(_ request: Request, upTo size: Int) async throws -> Data {
    let body = try await withTimeout(uploadTime.limit(for: Int64(size))) {
      do {
        return try await request.body.collect(upTo: size)
      } catch is NIOTooManyBytesError {
        throw APIError(.limitReached, detail: "The body is too large")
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
    let data = try await read(request, upTo: limits.jobRequestBytes)
    guard let job = try? JSONDecoder().decode(JobRequest.self, from: data) else {
      throw APIError(.malformedRequest, detail: "This is not a job")
    }
    let stored = try await store.submit(job, from: context.client)
    return .json(JobStatus(stored), status: .created)
  }

  @Sendable
  private func jobs(_ request: Request, _ context: ClientRequestContext) async -> Response {
    .json(await store.jobs(of: context.client).map(JobStatus.init))
  }

  @Sendable
  private func job(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    .json(JobStatus(try await store.job(try context.job(), of: context.client)))
  }

  @Sendable
  private func cancel(
    _ request: Request, _ context: ClientRequestContext
  ) async throws -> Response {
    let decision = try await store.cancel(try context.job(), of: context.client)
    return .json(JobCancellation(decision: decision))
  }
}

/// How long an upload may take. This is a deadline and a minimum speed in one.
public struct UploadTime: Hashable, Sendable {
  public var base: Duration
  public var bytesPerSecond: Int64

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
