import Crypto
import Foundation
import XcodeLinuxCloudCore

/// Everything that the coordinator keeps on disk (ADR-0008).
///
/// Jobs and artifacts share one actor, so that an artifact cannot expire while a job that needs it
/// is being submitted. Long work on files happens outside of the actor.
public actor Store {
  public enum UploadResult: Hashable, Sendable {
    case stored
    /// The client has this file already. The content was not read.
    case alreadyStored
  }

  /// Artifacts that were damaged or incomplete at the start and are gone. Their clients can upload
  /// them again. An unfinished job that needs one fails at the runner.
  public nonisolated let droppedArtifacts: [ArtifactKey]

  private let limits: StoreLimits
  private let clientsURL: URL
  private let now: @Sendable () -> Date
  private let freeBytes: @Sendable () throws -> Int64
  private var jobDirectory: JobDirectory
  private var clients: [ClientID: ClientArtifacts] = [:]
  private var runningUploads = 0
  /// Announced space that running uploads have not used yet, or only in part.
  private var reservedBytes: Int64 = 0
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
  ///
  /// - Parameter directory: Only this user may have access. Its parent must exist.
  public init(directory: URL, limits: StoreLimits) throws {
    try self.init(directory: directory, limits: limits, now: { Date() }, freeBytes: nil)
  }

  init(
    directory: URL, limits: StoreLimits, now: @escaping @Sendable () -> Date,
    freeBytes: (@Sendable () throws -> Int64)?
  ) throws {
    self.limits = limits
    self.now = now
    let path = directory.path(percentEncoded: false)
    self.freeBytes =
      freeBytes ?? {
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: path)
        guard let free = attributes[.systemFreeSize] as? NSNumber else {
          throw SystemError("Reading the free space", code: EINVAL)
        }
        return free.int64Value
      }
    let root = try StorageDirectory(directory)
    lock = try Lock(root.path("lock"))
    jobDirectory = try JobDirectory(directory.appending(path: "jobs"))
    clientsURL = directory.appending(path: "clients")
    var dropped: [ArtifactKey] = []
    for name in try StorageDirectory(clientsURL).names() {
      let url = clientsURL.appending(path: name)
      guard let uuid = UUID(uuidString: name), ClientID(uuid).description == name else {
        throw StoreError.unreadableFile(
          url.path(percentEncoded: false), reason: "The name is not a client")
      }
      let artifacts = try ClientArtifacts(url)
      dropped += artifacts.droppedManifests.map { ArtifactKey(client: ClientID(uuid), id: $0) }
      clients[ClientID(uuid)] = artifacts
    }
    droppedArtifacts = dropped
  }

  // MARK: Uploads

  /// Receives one file and keeps it only if its size and digest are as announced.
  ///
  /// The caller must end a body that is too slow. The store waits for it without a time limit.
  public func upload<Body: AsyncSequence & Sendable>(
    _ digest: ContentDigest, size: Int64, from client: ClientID, body: Body
  ) async throws -> UploadResult where Body.Element: DataProtocol & Sendable {
    guard (0...limits.manifest.fileBytes).contains(size) else {
      throw StoreError.limitReached(.fileSize)
    }
    try createArtifacts(of: client)
    try beginUpload(from: client)
    defer { endUpload(from: client) }

    try await verifyStoredFile(digest, of: client)
    if try keepStoredFile(digest, size: size, of: client) { return .alreadyStored }

    // Other uploads of this client may add files too before this one ends.
    guard
      artifacts(of: client).files.count + artifacts(of: client).runningUploads
        <= limits.client.files
    else { throw StoreError.limitReached(.files) }
    let cost = ClientArtifacts.cost(size)
    try reserve(cost, for: client)
    reservedBytes += cost
    defer { reservedBytes -= cost }

    let temporary = artifacts(of: client).temporaryFile()
    do {
      try await Self.receive(
        body, digest: digest, size: size, path: temporary.path, date: now())
      // Another upload of the same file may have finished first.
      if try keepStoredFile(digest, size: size, of: client) {
        artifacts(of: client).discard(temporaryName: temporary.name)
        clients[client]?.release(cost)
        return .alreadyStored
      }
      try clients[client]?.publish(
        temporaryName: temporary.name, as: digest, size: size, at: now())
      return .stored
    } catch {
      artifacts(of: client).discard(temporaryName: temporary.name)
      clients[client]?.release(cost)
      throw error
    }
  }

  /// Checks a file from an earlier run of the coordinator when a client mentions it again.
  ///
  /// The file could be damaged. Without this check, its client would hear forever that the file is
  /// stored, and could never repair it.
  private func verifyStoredFile(_ digest: ContentDigest, of client: ClientID) async throws {
    guard let file = artifacts(of: client).files[digest], !file.isVerified else { return }
    let path = artifacts(of: client).path(of: digest)
    let actual: ContentDigest?
    do {
      actual = try await Self.digest(ofFileAt: path)
    } catch let error as SystemError where error.code == ENOENT {
      actual = nil
    }
    // Another upload may have replaced the file in the meantime.
    guard artifacts(of: client).files[digest]?.isVerified == false else { return }
    if actual == digest {
      clients[client]?.markVerified(digest)
    } else {
      try clients[client]?.removeFile(digest)
    }
  }

  /// Renews a stored file. Returns `false` if there is none, or if it has disappeared.
  private func keepStoredFile(
    _ digest: ContentDigest, size: Int64, of client: ClientID
  ) throws -> Bool {
    guard let file = artifacts(of: client).files[digest] else { return false }
    guard file.size == size else { throw StoreError.sizeMismatch }
    do {
      try clients[client]?.touchFile(digest, at: now())
      return true
    } catch let error as SystemError where error.code == ENOENT {
      try clients[client]?.removeFile(digest)
      return false
    }
  }

  @concurrent
  private static func receive<Body: AsyncSequence & Sendable>(
    _ body: Body, digest: ContentDigest, size: Int64, path: String, date: Date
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
    // Cancelling the task ends the body early, which would look like a wrong size.
    try Task.checkCancellation()
    guard remaining == 0 else { throw StoreError.sizeMismatch }
    guard ContentDigest(hash.finalize()) == digest else { throw StoreError.digestMismatch }
    try file.setModificationDate(date)
    try file.synchronize()
  }

  @concurrent
  private static func digest(ofFileAt path: String) async throws -> ContentDigest {
    let file = try FileDescriptor.openForReading(path)
    var hash = SHA256()
    while true {
      let part = try file.read(upTo: 1 << 20)
      if part.isEmpty { return ContentDigest(hash.finalize()) }
      hash.update(data: part)
    }
  }

  // MARK: Artifacts

  /// Accepts a manifest after all of its files.
  public func acceptManifest(
    _ data: Data, id: ContentDigest, from client: ClientID
  ) async throws {
    guard data.count <= limits.manifest.manifestBytes else {
      throw StoreError.manifestRejected(.manifestTooLarge)
    }
    try createArtifacts(of: client)
    if artifacts(of: client).manifests[id] != nil {
      return try clients[client]?.touchManifest(id, at: now()) ?? ()
    }
    // Reading a large manifest takes a while, so it counts as an upload and does not block others.
    try beginUpload(from: client)
    defer { endUpload(from: client) }
    let content = try await Self.read(data, id: id, limits: limits.manifest)

    if artifacts(of: client).manifests[id] != nil { return }
    guard artifacts(of: client).manifests.count < limits.client.manifests else {
      throw StoreError.limitReached(.manifests)
    }
    let cost = ClientArtifacts.cost(Int64(data.count))
    try reserve(cost, for: client)
    do {
      try clients[client]?.accept(content, data: data, id: id, at: now())
    } catch {
      clients[client]?.release(cost)
      throw error
    }
  }

  @concurrent
  private static func read(
    _ data: Data, id: ContentDigest, limits: ArtifactManifest.Limits
  ) async throws -> ArtifactManifest {
    do {
      return try ArtifactManifest(untrusted: data, id: id, limits: limits)
    } catch {
      throw StoreError.manifestRejected(error)
    }
  }

  public func manifestData(_ key: ArtifactKey) throws -> Data {
    guard let artifacts = clients[key.client] else { throw StoreError.unknownArtifact }
    return try artifacts.manifestData(key.id)
  }

  /// Opens a file that belongs to the artifact.
  public func open(_ file: ContentDigest, in key: ArtifactKey) throws -> OpenFile {
    guard let artifacts = clients[key.client] else { throw StoreError.unknownArtifact }
    return try artifacts.open(file, in: key.id)
  }

  /// The space on the disk that a client uses, including announced uploads.
  public func usedBytes(by client: ClientID) -> Int64 {
    clients[client]?.usedBytes ?? 0
  }

  // MARK: Limits

  private func artifacts(of client: ClientID) -> ClientArtifacts {
    guard let artifacts = clients[client] else {
      preconditionFailure("createArtifacts(of:) comes first")
    }
    return artifacts
  }

  private func createArtifacts(of client: ClientID) throws {
    guard clients[client] == nil else { return }
    clients[client] = try ClientArtifacts(clientsURL.appending(path: client.description))
  }

  private func beginUpload(from client: ClientID) throws(StoreError) {
    guard runningUploads < limits.uploads,
      artifacts(of: client).runningUploads < limits.client.uploads
    else { throw .limitReached(.uploads) }
    runningUploads += 1
    clients[client]?.beginUpload()
  }

  private func endUpload(from client: ClientID) {
    runningUploads -= 1
    clients[client]?.endUpload()
  }

  private func reserve(_ bytes: Int64, for client: ClientID) throws {
    let used = artifacts(of: client).usedBytes
    let total = clients.values.reduce(0) { $0 + $1.usedBytes }
    guard used + bytes <= limits.client.bytes, total + bytes <= limits.totalBytes else {
      throw StoreError.limitReached(.space)
    }
    guard try freeBytes() - reservedBytes - bytes >= limits.freeBytes else {
      throw StoreError.limitReached(.freeSpace)
    }
    clients[client]?.reserve(bytes)
  }

  // MARK: Jobs of a client

  /// Accepts a job whose artifact this client has uploaded.
  public func submit(_ request: JobRequest, from client: ClientID) throws -> StoredJob {
    guard try JSONEncoder().encode(request).count <= limits.jobRequestBytes else {
      throw StoreError.limitReached(.jobRequestSize)
    }
    let now = now()
    let stored = StoredJob(
      job: Job(request: request, maximumAttempts: limits.attemptsPerJob), client: client,
      submittedAt: now)
    guard clients[client]?.manifests[stored.artifact.id] != nil else {
      throw StoreError.unknownArtifact
    }
    let others = jobs(of: client)
    if others.count >= limits.client.jobs {
      guard let oldest = others.first(where: \.isFinished) else {
        throw StoreError.limitReached(.jobs)
      }
      try jobDirectory.remove(oldest.job.id)
    }
    try clients[client]?.touchManifest(stored.artifact.id, at: now)
    try jobDirectory.save(stored, at: now)
    return stored
  }

  /// A job of this client. For the job of another client, the answer is the same as for none.
  public func job(_ id: JobID, of client: ClientID) throws(StoreError) -> StoredJob {
    guard let stored = jobDirectory.jobs[id], stored.client == client else { throw .unknownJob }
    return stored
  }

  /// The jobs of this client in the order of their submission.
  public func jobs(of client: ClientID) -> [StoredJob] {
    allJobs().filter { $0.client == client }
  }

  public func cancel(_ id: JobID, of client: ClientID) throws -> Job.CancellationDecision {
    _ = try job(id, of: client)
    return try update(id) { try $0.requestCancellation() }
  }

  // MARK: Jobs for the queue and the runners

  /// The jobs of all clients in the order of their submission. Never pass them on to a client.
  public func allJobs() -> [StoredJob] {
    jobDirectory.jobs.values.sorted {
      ($0.submittedAt, $0.job.id.description) < ($1.submittedAt, $1.job.id.description)
    }
  }

  /// Changes a job and stores the result before it returns.
  ///
  /// If the change or the storage fails, the job stays as it was. This does not check who asks, so
  /// use it only for the queue and the runners.
  public func update<Result: Sendable>(
    _ id: JobID, _ change: @Sendable (inout Job) throws -> Result
  ) throws -> Result {
    guard let before = jobDirectory.jobs[id] else { throw StoreError.unknownJob }
    var stored = before
    let result = try change(&stored.job)
    guard stored != before else { return result }
    let now = now()
    stored.recordChange(from: before.job.state, at: now)
    if stored.isFinished, !before.isFinished {
      // The user may want to submit the job again, so its artifact is not old yet. A failure only
      // shortens that time, and must not keep the job from ending.
      try? clients[stored.client]?.touchManifest(stored.artifact.id, at: now)
    }
    try jobDirectory.save(stored, at: now)
    return result
  }

  // MARK: Expiry

  public struct Expiry: Hashable, Sendable {
    /// How long a job is kept after its end.
    public var jobs: TimeInterval
    /// How long an artifact is kept after its last upload or the end of its last job.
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
  ///
  /// It continues after a failure and throws the first one at the end.
  public func expire(_ expiry: Expiry) throws {
    let now = now()
    var firstError: (any Error)?
    for (id, stored) in jobDirectory.jobs {
      guard let finishedAt = stored.finishedAt,
        now.timeIntervalSince(finishedAt) > expiry.jobs
      else { continue }
      do { try jobDirectory.remove(id) } catch { firstError = firstError ?? error }
    }
    let inUse = Set(jobDirectory.jobs.values.filter { !$0.isFinished }.map(\.artifact))
    for client in clients.keys {
      let error = clients[client]?.expire(
        manifestsBefore: now.addingTimeInterval(-expiry.manifests),
        filesBefore: now.addingTimeInterval(-expiry.files),
        inUse: Set(inUse.filter { $0.client == client }.map(\.id)))
      firstError = firstError ?? error ?? nil
    }
    if let firstError { throw firstError }
  }
}
