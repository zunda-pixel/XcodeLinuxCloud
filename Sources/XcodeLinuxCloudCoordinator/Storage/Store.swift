import Crypto
import Foundation
import XcodeLinuxCloudCore

public enum StoreError: Error, Hashable, Sendable {
  /// Another coordinator uses the same directory.
  case alreadyInUse
  /// The coordinator does not start with a file that it cannot read, because ignoring a job could
  /// run it twice.
  case unreadableFile(String)
  case storageFull
  case fileTooLarge
  /// The client sent more or fewer bytes than it announced.
  case sizeMismatch
  case digestMismatch
  case manifestRejected(ArtifactManifest.Rejection)
  /// The manifest lists files that this client has not uploaded with this size.
  case missingFiles(Set<ContentDigest>)
  /// This client has no such artifact, or the artifact has no such file.
  case unknownArtifact
  case unknownJob
}

/// Everything that the coordinator keeps on disk (ADR-0008).
///
/// Jobs and artifacts share one actor, so that an artifact cannot expire while a job that needs it
/// is being submitted.
public actor Store {
  public struct Limits: Hashable, Sendable {
    public var manifest: ArtifactManifest.Limits
    /// The space for the files and manifests of one client.
    public var bytesPerClient: Int64
    public var attemptsPerJob: Int

    public init(manifest: ArtifactManifest.Limits, bytesPerClient: Int64, attemptsPerJob: Int) {
      self.manifest = manifest
      self.bytesPerClient = bytesPerClient
      self.attemptsPerJob = attemptsPerJob
    }
  }

  public enum UploadResult: Hashable, Sendable {
    case stored
    /// The client has this file already. The content was not read.
    case alreadyStored
  }

  private let limits: Limits
  private let clientsURL: URL
  private let now: @Sendable () -> Date
  private var jobDirectory: JobDirectory
  private var clients: [ClientID: ClientArtifacts] = [:]
  private let lock: Lock

  /// Keeps the lock file open for as long as the store exists.
  private final class Lock: Sendable {
    private let file: FileDescriptor

    init(_ path: String) throws {
      guard let file = try FileDescriptor.lock(path) else { throw StoreError.alreadyInUse }
      self.file = file
    }
  }

  /// Reads everything in the directory, or creates it.
  public init(
    directory: URL, limits: Limits, now: @escaping @Sendable () -> Date = { Date() }
  ) throws {
    self.limits = limits
    self.now = now
    let root = try StorageDirectory(directory)
    lock = try Lock(root.path("lock"))
    jobDirectory = try JobDirectory(directory.appending(path: "jobs"))
    clientsURL = directory.appending(path: "clients")
    for name in try StorageDirectory(clientsURL).names() {
      guard let uuid = UUID(uuidString: name), ClientID(uuid).description == name else {
        throw StoreError.unreadableFile(
          clientsURL.appending(path: name).path(percentEncoded: false))
      }
      clients[ClientID(uuid)] = try ClientArtifacts(
        clientsURL.appending(path: name), limits: limits.manifest)
    }
  }

  // MARK: Artifacts

  /// Receives one file and keeps it only if its size and digest are as announced.
  public func upload<Body: AsyncSequence & Sendable>(
    _ digest: ContentDigest, size: Int64, from client: ClientID, body: Body
  ) async throws -> UploadResult where Body.Element: DataProtocol & Sendable {
    guard (0...limits.manifest.fileBytes).contains(size) else { throw StoreError.fileTooLarge }
    try createArtifacts(of: client)
    if try clients[client]?.touchFile(digest, at: now()) == true { return .alreadyStored }
    try clients[client]?.reserve(size, maximum: limits.bytesPerClient)
    var isPublished = false
    defer { if !isPublished { clients[client]?.release(size) } }

    guard let temporary = clients[client]?.temporaryFile() else { throw StoreError.unknownArtifact }
    do {
      try await Self.receive(body, digest: digest, size: size, path: temporary.path)
      // Another upload of the same file may have finished first.
      if try clients[client]?.touchFile(digest, at: now()) == true {
        clients[client]?.discard(temporaryName: temporary.name)
        return .alreadyStored
      }
      try clients[client]?.publish(
        temporaryName: temporary.name, as: digest, size: size, at: now())
      isPublished = true
      return .stored
    } catch {
      clients[client]?.discard(temporaryName: temporary.name)
      throw error
    }
  }

  @concurrent
  private static func receive<Body: AsyncSequence & Sendable>(
    _ body: Body, digest: ContentDigest, size: Int64, path: String
  ) async throws where Body.Element: DataProtocol & Sendable {
    let file = try FileDescriptor.create(path)
    var hash = SHA256()
    var remaining = size
    for try await part in body {
      guard part.count <= remaining else { throw StoreError.sizeMismatch }
      remaining -= Int64(part.count)
      hash.update(data: part)
      try file.write(part)
    }
    guard remaining == 0 else { throw StoreError.sizeMismatch }
    guard ContentDigest(hash.finalize()) == digest else { throw StoreError.digestMismatch }
    try file.synchronize()
  }

  /// Accepts a manifest after all of its files.
  public func acceptManifest(_ data: Data, id: ContentDigest, from client: ClientID) throws {
    try createArtifacts(of: client)
    if try clients[client]?.touchManifest(id, at: now()) == true { return }
    let size = Int64(data.count)
    try clients[client]?.reserve(size, maximum: limits.bytesPerClient)
    do {
      try clients[client]?.accept(data, id: id, limits: limits.manifest, at: now())
    } catch {
      clients[client]?.release(size)
      throw error
    }
  }

  public func manifestData(_ key: ArtifactKey) throws -> Data {
    guard let artifacts = clients[key.client] else { throw StoreError.unknownArtifact }
    return try artifacts.manifestData(key.id)
  }

  /// The location of a file that belongs to the artifact.
  public func location(of file: ContentDigest, in key: ArtifactKey) throws -> URL {
    guard let artifacts = clients[key.client] else { throw StoreError.unknownArtifact }
    return try artifacts.location(of: file, in: key.id)
  }

  public func usedBytes(by client: ClientID) -> Int64 {
    clients[client]?.usedBytes ?? 0
  }

  private func createArtifacts(of client: ClientID) throws {
    guard clients[client] == nil else { return }
    clients[client] = try ClientArtifacts(
      clientsURL.appending(path: client.description), limits: limits.manifest)
  }

  // MARK: Jobs

  /// Accepts a job whose artifact this client has uploaded.
  public func submit(_ request: JobRequest, from client: ClientID) throws -> StoredJob {
    switch request.work {
    case .iOSDeviceTests(let artifact, _):
      guard clients[client]?.manifests[artifact] != nil else { throw StoreError.unknownArtifact }
    }
    let stored = StoredJob(
      job: Job(request: request, maximumAttempts: limits.attemptsPerJob), client: client,
      submittedAt: now())
    try jobDirectory.save(stored)
    return stored
  }

  public func job(_ id: JobID) throws -> StoredJob {
    guard let stored = jobDirectory.jobs[id] else { throw StoreError.unknownJob }
    return stored
  }

  /// All jobs in the order of their submission.
  public func jobs() -> [StoredJob] {
    jobDirectory.jobs.values.sorted {
      ($0.submittedAt, $0.job.id.description) < ($1.submittedAt, $1.job.id.description)
    }
  }

  /// Changes a job and stores the result before it returns.
  ///
  /// If the change or the storage fails, the job stays as it was.
  public func update<Result: Sendable>(
    _ id: JobID, _ change: @Sendable (inout Job) throws -> Result
  ) throws -> Result {
    var stored = try job(id)
    let result = try change(&stored.job)
    if case .finished = stored.job.state, stored.finishedAt == nil { stored.finishedAt = now() }
    if stored != jobDirectory.jobs[id] { try jobDirectory.save(stored) }
    return result
  }

  // MARK: Expiry

  public struct Expiry: Hashable, Sendable {
    /// How long a finished job is kept.
    public var jobs: TimeInterval
    /// How long a manifest is kept that no unfinished job uses.
    public var manifests: TimeInterval
    /// How long a file is kept that no manifest lists.
    public var files: TimeInterval

    public init(jobs: TimeInterval, manifests: TimeInterval, files: TimeInterval) {
      self.jobs = jobs
      self.manifests = manifests
      self.files = files
    }
  }

  /// Deletes what is older than the given periods and no longer needed.
  public func expire(_ expiry: Expiry) throws {
    let now = now()
    for (id, stored) in jobDirectory.jobs {
      guard let finishedAt = stored.finishedAt,
        now.timeIntervalSince(finishedAt) > expiry.jobs
      else { continue }
      try jobDirectory.remove(id)
    }
    let inUse = Set(jobDirectory.jobs.values.compactMap(\.artifactInUse))
    for client in clients.keys {
      try clients[client]?.expire(
        manifestsBefore: now.addingTimeInterval(-expiry.manifests),
        filesBefore: now.addingTimeInterval(-expiry.files),
        inUse: Set(inUse.filter { $0.client == client }.map(\.id)))
    }
  }
}
