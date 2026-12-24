import XcodeLinuxCloudCore

/// Why the store refused something.
///
/// A client may see every case except the first five, which concern the start and name paths. All
/// other errors, such as a failed write, are internal too.
public enum StoreError: Error, Hashable, Sendable {
  /// See ``StoreLimits/areConsistent``.
  case inconsistentLimits
  /// Another coordinator uses the same directory.
  case alreadyInUse
  /// Another user could change the files in this directory, or it belongs to somebody else.
  case unsafeDirectory(String)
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
  /// This client has no such job.
  case unknownJob

  public enum Limit: Hashable, Sendable {
    case fileSize
    case jobRequestSize
    case space
    case files
    case manifests
    case jobs
    case uploads
    /// The disk is almost full. The rest is kept for the state of the jobs.
    case freeSpace
  }
}
