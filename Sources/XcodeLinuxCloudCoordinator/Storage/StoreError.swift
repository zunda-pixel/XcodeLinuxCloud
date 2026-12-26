import XcodeLinuxCloudCore

/// Why the store refused something.
///
/// A client may see every case except the first three, which concern the start and name paths. All
/// other errors, such as a failed write, are internal too.
public enum StoreError: Error, Hashable, Sendable {
  /// See ``StoreLimits/areConsistent``.
  case inconsistentLimits
  /// The coordinator does not start with a job that it cannot read, because ignoring a job could
  /// run it twice.
  case unreadableFile(String, reason: String)
  /// A newer coordinator wrote this file.
  case unknownFormatVersion(String, Int)

  /// The client, or all clients together, would exceed a limit.
  case limitReached(Limit)
  /// The client sent more or fewer bytes than it announced.
  case sizeMismatch
  case digestMismatch
  case manifestRejected(ArtifactManifest.Rejection)
  /// The manifest lists files that this client has not uploaded with this size.
  case missingFiles(Set<ContentDigest>)
  /// This client has no such artifact, or the artifact has no such file.
  case unknownArtifact
  /// This client has no such job, or the runner has no such attempt.
  case unknownJob
  /// The runner has not sent this about the job, or there is nothing to send.
  case noResults

  public enum Limit: Hashable, Sendable {
    case fileSize
    case jobRequestSize
    case resultSize
    case space
    case files
    case manifests
    case jobs
    case uploads
    /// The disk is almost full. The rest is kept for the state of the jobs.
    case freeSpace
  }
}

extension StoreError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .inconsistentLimits: "The limits contradict each other."
    case .unreadableFile(let path, let reason): "The file \(path) cannot be read: \(reason)"
    case .unknownFormatVersion(let path, let version):
      "The file \(path) has the format \(version), which only a newer version knows."
    case .limitReached(let limit): "The limit \(limit) is reached."
    case .sizeMismatch: "The size is not as announced."
    case .digestMismatch: "The digest is not as announced."
    case .manifestRejected(let rejection): "The manifest was refused: \(rejection)"
    case .missingFiles(let files): "\(files.count) files are missing."
    case .unknownArtifact: "There is no such artifact."
    case .unknownJob: "There is no such job."
    case .noResults: "There are no such results of the job."
    }
  }
}
