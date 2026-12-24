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
    case internalError
  }

  public var code: Code
  /// More about the reason, for people.
  public var detail: String?
  /// Files to upload. There may be more, which the next attempt reports.
  public var missingFiles: [ContentDigest]?

  public init(_ code: Code, detail: String? = nil, missingFiles: [ContentDigest]? = nil) {
    self.code = code
    self.detail = detail
    self.missingFiles = missingFiles
  }
}
