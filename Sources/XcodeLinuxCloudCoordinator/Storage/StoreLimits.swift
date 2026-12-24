import XcodeLinuxCloudCore

/// What clients may use. Every limit has a value, because a client can be hostile.
public struct StoreLimits: Hashable, Sendable {
  /// Limits for one client.
  public struct Client: Hashable, Sendable {
    /// Space for files and manifests. Every file counts as whole blocks, like on the disk.
    public var bytes: Int64
    public var files: Int
    public var manifests: Int
    /// Jobs of any state. A new job replaces the oldest finished one if there are too many.
    public var jobs: Int
    /// Uploads at the same time.
    public var uploads: Int

    public init(bytes: Int64, files: Int, manifests: Int, jobs: Int, uploads: Int) {
      self.bytes = bytes
      self.files = files
      self.manifests = manifests
      self.jobs = jobs
      self.uploads = uploads
    }
  }

  public var manifest: ArtifactManifest.Limits
  public var client: Client
  /// Space for the files and manifests of all clients together.
  public var totalBytes: Int64
  /// Uploads of all clients at the same time. Each one needs a file descriptor.
  public var uploads: Int
  /// The size of a job request as JSON.
  public var jobRequestBytes: Int
  /// Uploads stop when less than this is free on the disk, so that jobs can still change.
  public var freeBytes: Int64
  public var attemptsPerJob: Int

  public init(
    manifest: ArtifactManifest.Limits, client: Client, totalBytes: Int64, uploads: Int,
    jobRequestBytes: Int, freeBytes: Int64, attemptsPerJob: Int
  ) {
    self.manifest = manifest
    self.client = client
    self.totalBytes = totalBytes
    self.uploads = uploads
    self.jobRequestBytes = jobRequestBytes
    self.freeBytes = freeBytes
    self.attemptsPerJob = attemptsPerJob
  }
}
