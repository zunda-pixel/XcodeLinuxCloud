/// Why the coordinator refused a request.
///
/// It never contains details about the host. Everything unexpected is ``Code/internalError``.
public struct APIError: Error, Hashable, Sendable, Codable {
  public enum Code: String, Sendable, Codable {
    /// There is no valid token. The answer does not tell what is wrong with it.
    case unauthorized
    /// The token is valid, but its role cannot do this.
    case forbidden
    case notFound
    case malformedRequest
    /// See ``APIError/limit``.
    case limitReached
    /// The upload took longer than its size allows.
    case tooSlow
    case sizeMismatch
    case digestMismatch
    case manifestRejected
    /// The artifact needs the files in ``APIError/missingFiles`` first.
    case missingFiles
    case unknownArtifact
    case unknownJob
    /// The job has no results or no output of the tests, or not yet.
    case noResults
    /// Only for runners. The job is no longer in a state in which the runner can do this.
    case staleAttempt
    /// Only for runners. The coordinator has restarted. The runner announces itself again.
    case unknownSession
    /// Only for runners. Another process uses the same token. This one has to end.
    case replacedSession
    /// Another machine used the secret first, or it was used twice.
    case pairingAlreadyUsed
    case pairingDeclined
    case pairingExpired
    /// The coordinator is ending. The same request can succeed later.
    case unavailable
    case internalError
  }

  public enum Limit: String, Sendable, Codable {
    /// The request can never succeed as it is.
    case fileSize, bodySize
    /// The client must remove something or wait until something expires.
    case space, files, manifests, jobs
    /// The disk of the coordinator is almost full.
    case freeSpace
    /// Trying again soon can help.
    case uploads
  }

  public var code: Code
  /// The limit, if ``code`` is ``Code/limitReached``.
  public var limit: Limit?
  /// More about the reason, for people.
  public var detail: String?
  /// Files to upload. There may be more, which the next attempt reports.
  public var missingFiles: [ContentDigest]?

  public init(
    _ code: Code, limit: Limit? = nil, detail: String? = nil,
    missingFiles: [ContentDigest]? = nil
  ) {
    self.code = code
    self.limit = limit
    self.detail = detail
    self.missingFiles = missingFiles
  }
}
