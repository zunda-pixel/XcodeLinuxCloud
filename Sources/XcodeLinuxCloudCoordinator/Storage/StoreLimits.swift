import XcodeLinuxCloudCore

/// What clients may use. Every limit has a value, because a client can be hostile.
public struct StoreLimits: Hashable, Sendable {
  /// Limits for one client.
  public struct Client: Hashable, Sendable {
    /// Space for files and manifests. Every file counts as whole blocks, like on the disk.
    public var bytes: Int64
    public var files: Int
    public var manifests: Int
    /// Jobs of any state. A new job replaces the oldest finished one if there are too many, unless
    /// that one may still use the iPhone.
    public var jobs: Int
    /// Uploads at the same time.
    public var uploads: Int
    /// Jobs whose output of the tests is kept. The oldest one goes first.
    public var logs: Int

    public init(
      bytes: Int64, files: Int, manifests: Int, jobs: Int, uploads: Int, logs: Int = 100
    ) {
      self.bytes = bytes
      self.files = files
      self.manifests = manifests
      self.jobs = jobs
      self.uploads = uploads
      self.logs = logs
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
  /// Uploads stop when less than this is free on the disk, so that jobs can still change. The part
  /// of a running upload that is already written counts twice until the upload ends.
  public var freeBytes: Int64
  public var attemptsPerJob: Int
  /// The results of one job as JSON.
  public var reportBytes: Int
  /// What the tests of one job printed. The runner shortens a longer output.
  public var logBytes: Int64

  public init(
    manifest: ArtifactManifest.Limits, client: Client, totalBytes: Int64, uploads: Int,
    jobRequestBytes: Int, freeBytes: Int64, attemptsPerJob: Int,
    reportBytes: Int = ResultLimits.reportBytes,
    logBytes: Int64 = Int64(ResultLimits.logBytes)
  ) {
    self.manifest = manifest
    self.client = client
    self.totalBytes = totalBytes
    self.uploads = uploads
    self.jobRequestBytes = jobRequestBytes
    self.freeBytes = freeBytes
    self.attemptsPerJob = attemptsPerJob
    self.reportBytes = reportBytes
    self.logBytes = logBytes
  }

  /// Enough for a few apps of one owner.
  public static let standard = StoreLimits(
    manifest: .standard,
    client: .init(bytes: 20 << 30, files: 100_000, manifests: 50, jobs: 500, uploads: 4),
    totalBytes: 50 << 30, uploads: 16, jobRequestBytes: 64 << 10, freeBytes: 5 << 30,
    attemptsPerJob: 3)

  /// One client must not be able to use up what all share. The highest limit keeps sums of sizes
  /// from overflowing. A negative size or a job without attempts would end the process.
  var areConsistent: Bool {
    client.bytes < totalBytes && totalBytes <= 1 << 60 && manifest.fileBytes <= totalBytes
      && client.uploads < uploads && manifest.fileBytes >= 0 && attemptsPerJob >= 1
      && reportBytes >= 0 && logBytes >= 0 && client.logs >= 1
  }
}
