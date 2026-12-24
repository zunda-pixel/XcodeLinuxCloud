import Foundation
import HTTPTypes
import Hummingbird
import XcodeLinuxCloudCore

/// Turns every error into an answer that is safe to send.
struct ErrorAnswers: RouterMiddleware {
  func handle(
    _ request: Request, context: CoordinatorRequestContext,
    next: (Request, CoordinatorRequestContext) async throws -> Response
  ) async throws -> Response {
    do {
      return try await next(request, context)
    } catch {
      let answer = APIError(from: error)
      if answer.code == .internalError {
        // Only the journal of the host may have the details.
        context.logger.error("A request failed", metadata: ["error": "\(error)"])
      }
      return answer.response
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
    case let error as HTTPError:
      switch error.status {
      case .notFound: self.init(.notFound)
      case .contentTooLarge: self.init(.limitReached)
      case let status where status.kind == .clientError: self.init(.malformedRequest)
      default: self.init(.internalError)
      }
    default: self.init(.internalError)
    }
  }

  private init(from error: StoreError) {
    switch error {
    case .inconsistentLimits, .alreadyInUse, .unsafeDirectory, .unreadableFile,
      .unknownFormatVersion:
      self.init(.internalError)
    case .limitReached(let limit): self.init(.limitReached, detail: "\(limit)")
    case .sizeMismatch: self.init(.sizeMismatch)
    case .digestMismatch: self.init(.digestMismatch)
    case .manifestRejected(let rejection):
      self.init(.manifestRejected, detail: "\(rejection)")
    case .missingFiles(let digests):
      let sorted = digests.sorted { $0.hexadecimal < $1.hexadecimal }
      self.init(.missingFiles, missingFiles: Array(sorted.prefix(Self.maximumMissingFiles)))
    case .unknownArtifact: self.init(.unknownArtifact)
    case .unknownJob: self.init(.unknownJob)
    }
  }

  private var status: HTTPResponse.Status {
    switch code {
    case .unauthorized: .unauthorized
    case .forbidden: .forbidden
    case .notFound, .unknownArtifact, .unknownJob: .notFound
    case .malformedRequest, .sizeMismatch, .digestMismatch, .manifestRejected: .badRequest
    case .limitReached: .tooManyRequests
    case .tooSlow: .requestTimeout
    case .missingFiles: .conflict
    case .internalError: .internalServerError
    }
  }

  var response: Response {
    var response = Response.json(self, status: status)
    // Otherwise the server would read the rest of the request, however long it is.
    response.headers[.connection] = "close"
    if code == .unauthorized { response.headers[.wwwAuthenticate] = "Bearer" }
    return response
  }
}

extension Response {
  static func json(_ value: some Encodable, status: HTTPResponse.Status = .ok) -> Response {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    do {
      let data = try encoder.encode(value)
      return Response(
        status: status, headers: [.contentType: "application/json", .cacheControl: "no-store"],
        body: .init(byteBuffer: ByteBuffer(bytes: data)))
    } catch {
      return Response(status: .internalServerError, headers: [.connection: "close"])
    }
  }
}
