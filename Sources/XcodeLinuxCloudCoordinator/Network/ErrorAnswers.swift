import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOHTTP1
import NIOSSL
import XcodeLinuxCloudCore

/// An error after which ``ConnectionGuard`` closes the connection.
struct FinalAnswer: Error {
  let error: APIError
}

/// Turns every error into an answer that is safe to send.
struct ErrorAnswers: RouterMiddleware {
  func handle(
    _ request: Request, context: CoordinatorRequestContext,
    next: (Request, CoordinatorRequestContext) async throws -> Response
  ) async throws -> Response {
    do {
      return try await next(request, context)
    } catch let final as FinalAnswer {
      var response = try final.error.response()
      response.headers[.connection] = "close"
      return response
    } catch {
      let answer = APIError(from: error)
      if answer.code == .internalError {
        // Only the journal of the host may have the details.
        context.logger.error("A request failed", metadata: ["error": "\(error)"])
      }
      return try answer.response()
    }
  }
}

extension APIError {
  /// Longer lists would not help. The client uploads these first and asks again.
  private static let maximumMissingFiles = 1000

  init(from error: any Error) {
    switch error {
    case let error as APIError: self = error
    case let error as StoreError: self.init(from: error)
    case is Job.TransitionError: self.init(.staleAttempt)
    case let error as HTTPError:
      switch error.status {
      case .notFound: self.init(.notFound)
      case .contentTooLarge: self.init(.limitReached, limit: .bodySize)
      case let status where status.kind == .clientError: self.init(.malformedRequest)
      default: self.init(.internalError)
      }
    // The client broke the connection or the format. Clients must not be able to fill the journal.
    case is IOError, is ChannelError, is NIOSSLError, is HTTPParserError:
      self.init(.malformedRequest)
    case is CancellationError: self.init(.unavailable)
    default: self.init(.internalError)
    }
  }

  private init(from error: StoreError) {
    switch error {
    case .inconsistentLimits, .unreadableFile, .unknownFormatVersion:
      self.init(.internalError)
    case .limitReached(let limit): self.init(.limitReached, limit: Limit(limit))
    case .sizeMismatch: self.init(.sizeMismatch)
    case .digestMismatch: self.init(.digestMismatch)
    case .manifestRejected(let rejection):
      self.init(.manifestRejected, detail: "\(rejection)")
    case .missingFiles(let digests):
      let sorted = digests.sorted { $0.hexadecimal < $1.hexadecimal }
      self.init(.missingFiles, missingFiles: Array(sorted.prefix(Self.maximumMissingFiles)))
    case .unknownArtifact: self.init(.unknownArtifact)
    case .unknownJob: self.init(.unknownJob)
    case .noResults: self.init(.noResults)
    }
  }

  private var status: HTTPResponse.Status {
    switch code {
    case .unauthorized: .unauthorized
    case .forbidden: .forbidden
    case .notFound, .unknownArtifact, .unknownJob, .noResults: .notFound
    case .malformedRequest, .sizeMismatch, .digestMismatch, .manifestRejected: .badRequest
    case .limitReached:
      switch limit {
      case .fileSize, .bodySize: .contentTooLarge
      case .space, .files, .manifests, .jobs, .freeSpace:
        .init(code: 507, reasonPhrase: "Insufficient Storage")
      case .uploads, nil: .tooManyRequests
      }
    case .tooSlow: .requestTimeout
    case .missingFiles, .pairingAlreadyUsed, .staleAttempt, .unknownSession, .replacedSession:
      .conflict
    case .pairingDeclined: .forbidden
    case .pairingExpired: .gone
    case .unavailable: .serviceUnavailable
    case .internalError: .internalServerError
    }
  }

  func response() throws -> Response {
    var response = try Response.json(self, status: status)
    if code == .unauthorized { response.headers[.wwwAuthenticate] = "Bearer" }
    return response
  }
}

extension APIError.Limit {
  fileprivate init(_ limit: StoreError.Limit) {
    self =
      switch limit {
      case .fileSize: .fileSize
      case .jobRequestSize, .resultSize: .bodySize
      case .space: .space
      case .files: .files
      case .manifests: .manifests
      case .jobs: .jobs
      case .uploads: .uploads
      case .freeSpace: .freeSpace
      }
  }
}

extension Response {
  static func json(
    _ value: some Encodable, status: HTTPResponse.Status = .ok
  ) throws -> Response {
    Response(
      status: status, headers: [.contentType: "application/json", .cacheControl: "no-store"],
      body: .init(byteBuffer: ByteBuffer(bytes: try APICoding.encode(value))))
  }
}
