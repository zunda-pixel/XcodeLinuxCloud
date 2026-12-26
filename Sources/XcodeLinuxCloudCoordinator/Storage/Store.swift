import Crypto
import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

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

  /// Their clients can upload them again. Until then, an unfinished job that needs one fails at the
  /// runner.
  public nonisolated let droppedArtifacts: [DroppedArtifact]

  private let limits: StoreLimits
  private let clientsURL: URL
  private let now: @Sendable () -> Date
  private let freeBytes: @Sendable () throws -> Int64
  private var jobDirectory: RecordDirectory<StoredJob>
  private let results: JobResults
  /// One log for each job at a time, because each one needs space.
  private var arrivingLogs: Set<JobID> = []
  private var clients: [ClientID: ClientArtifacts] = [:]
  private var runningUploads = 0
  /// Announced space that running uploads have not used yet, or only in part.
  private var reservedBytes: Int64 = 0
  private let lock: DirectoryLock

  /// Reads everything in the directory, or creates it.
  ///
  /// - Parameter directory: Only this user may have access. Its parent must exist and be readable.
  public init(directory: URL, limits: StoreLimits) throws {
    try self.init(directory: directory, limits: limits, now: { Date() }, freeBytes: nil)
  }

  init(
    directory: URL, limits: StoreLimits, now: @escaping @Sendable () -> Date,
    freeBytes: (@Sendable () throws -> Int64)?
  ) throws {
    guard limits.areConsistent else { throw StoreError.inconsistentLimits }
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
    lock = try DirectoryLock(in: root)
    jobDirectory = try RecordDirectory(directory.appending(path: "jobs"))
    results = try JobResults(
      directory.appending(path: "results"), jobs: jobDirectory.records.keys)
    clientsURL = directory.appending(path: "clients")
    var dropped: [DroppedArtifact] = []
    for name in try StorageDirectory(clientsURL).names() {
      let url = clientsURL.appending(path: name)
      guard let uuid = UUID(uuidString: name), ClientID(uuid).description == name else {
        throw StoreError.unreadableFile(
          url.path(percentEncoded: false), reason: "The name is not a client")
      }
      let artifacts = try ClientArtifacts(url)
      dropped += artifacts.droppedManifests.map {
        DroppedArtifact(artifact: ArtifactKey(client: ClientID(uuid), id: $0), reason: $1)
      }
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

    try await verifyStoredFiles([digest], of: client)
    if try keepStoredFile(digest, size: size, of: client) { return .alreadyStored }

    // Other uploads of this client may add files too before this one ends.
    guard artifacts(of: client).fileCount(adding: digest) <= limits.client.files else {
      throw StoreError.limitReached(.files)
    }
    clients[client]?.beginFile(digest)
    defer { clients[client]?.endFile(digest) }
    let cost = ClientArtifacts.cost(size)
    try reserve(cost, for: client)
    reservedBytes += cost
    defer { reservedBytes -= cost }

    let temporary = artifacts(of: client).temporaryFile()
    do {
      let date = try await Self.receive(
        body, digest: digest, size: size, path: temporary.path, now: now)
      // Another upload of the same file may have finished first.
      if try keepStoredFile(digest, size: size, of: client) {
        artifacts(of: client).discard(temporaryName: temporary.name)
        clients[client]?.release(cost)
        return .alreadyStored
      }
      try clients[client]?.publish(
        temporaryName: temporary.name, as: digest, size: size, at: date)
      return .stored
    } catch {
      artifacts(of: client).discard(temporaryName: temporary.name)
      clients[client]?.release(cost)
      throw error
    }
  }

  /// Forgets stored files that have disappeared or were damaged between two runs.
  ///
  /// Without this check, a client would hear forever that such a file is stored, and could never
  /// repair it. The content of a file is read only once in each run.
  private func verifyStoredFiles(
    _ digests: Set<ContentDigest>, of client: ClientID
  ) async throws {
    let artifacts = artifacts(of: client)
    let stored = digests.compactMap { digest in
      artifacts.files[digest].map {
        StoredFile(digest: digest, path: artifacts.path(of: digest), isVerified: $0.isVerified)
      }
    }
    for (file, isIntact) in try await Self.check(stored) {
      // Another upload may have replaced the file in the meantime.
      guard let current = clients[client]?.files[file.digest],
        current.isVerified == file.isVerified
      else { continue }
      if isIntact {
        clients[client]?.markVerified(file.digest)
      } else if try !file.isVerified || !FileDescriptor.exists(file.path) {
        try clients[client]?.removeFile(file.digest)
      }
    }
  }

  private struct StoredFile {
    let digest: ContentDigest
    let path: String
    let isVerified: Bool
  }

  /// Returns the files that are not intact, and those whose content was read for the first time.
  @concurrent
  private static func check(_ files: [StoredFile]) async throws -> [(StoredFile, Bool)] {
    var results: [(StoredFile, Bool)] = []
    for file in files {
      try Task.checkCancellation()
      if file.isVerified {
        if try !FileDescriptor.exists(file.path) { results.append((file, false)) }
      } else {
        results.append((file, try digest(ofFileAt: file.path) == file.digest))
      }
    }
    return results
  }

  /// Returns `nil` for a file that is missing or that the disk can no longer read.
  private static func digest(ofFileAt path: String) throws -> ContentDigest? {
    do {
      let file = try FileDescriptor.openForReading(path)
      var hash = SHA256()
      while true {
        let part = try file.read(upTo: 1 << 20)
        if part.isEmpty { return ContentDigest(hash.finalize()) }
        hash.update(data: part)
      }
    } catch let error as SystemError where [ENOENT, EIO].contains(error.code) {
      return nil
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

  /// Returns the time when the upload ended, which is also the date of the file.
  @concurrent
  private static func receive<Body: AsyncSequence & Sendable>(
    _ body: Body, digest: ContentDigest?, size: Int64, path: String, now: @Sendable () -> Date
  ) async throws -> Date where Body.Element: DataProtocol & Sendable {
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
    let actual = ContentDigest(hash.finalize())
    guard digest == nil || digest == actual else { throw StoreError.digestMismatch }
    let date = now()
    try file.setModificationDate(date)
    try file.synchronize()
    return date
  }

  // MARK: Artifacts

  /// Accepts a manifest after all of its files, also if it is known already.
  public func acceptManifest(
    _ data: Data, id: ContentDigest, from client: ClientID
  ) async throws {
    guard data.count <= limits.manifest.manifestBytes else {
      throw StoreError.manifestRejected(.manifestTooLarge)
    }
    try createArtifacts(of: client)
    // Checking a large manifest takes a while, so it counts as an upload and does not block others.
    try beginUpload(from: client)
    defer { endUpload(from: client) }
    let content = try await Self.read(data, id: id, limits: limits.manifest)
    let digests = Set(content.files.map(\.sha256))
    try await verifyStoredFiles(digests, of: client)

    let missing = artifacts(of: client).missingFiles(of: content)
    guard missing.isEmpty else {
      // The client will send the missing files next. The others must not expire until then.
      let paths = clients[client]?.keepFiles(digests.subtracting(missing), at: now()) ?? []
      try await Self.setModificationDate(now(), of: paths)
      throw StoreError.missingFiles(missing)
    }
    // Needs no space, so it also works when a limit is reached.
    if try clients[client]?.renewManifest(id, at: now()) == true { return }
    let cost = ClientArtifacts.cost(Int64(data.count))
    // Before anything is deleted, because this can fail.
    try reserve(cost, for: client)
    do {
      if artifacts(of: client).manifests.count >= limits.client.manifests {
        // The client can send it again. Otherwise nothing could be uploaded until something expires.
        guard try clients[client]?.removeOldestManifest(except: artifactsInUse(by: client)) == true
        else { throw StoreError.limitReached(.manifests) }
      }
      try clients[client]?.accept(content, data: data, id: id, at: now())
    } catch {
      clients[client]?.release(cost)
      throw error
    }
  }

  @concurrent
  private static func setModificationDate(_ date: Date, of paths: [String]) async throws {
    for path in paths {
      do {
        try FileDescriptor.openForReading(path).setModificationDate(date)
      } catch let error as SystemError where error.code == ENOENT {
        continue
      }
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
    guard clients[client]?.isComplete(stored.artifact.id) == true else {
      throw StoreError.unknownArtifact
    }
    let others = jobDirectory.records.values.filter { $0.client == client }
    let excess = max(0, others.count + 1 - limits.client.jobs)
    // Nobody but the runner may remove the record that a job may still use the iPhone.
    let replaced =
      others.filter { $0.isFinished && !$0.mayStillBeRunning }
      .sorted { ($0.finishedAt ?? .distantPast) < ($1.finishedAt ?? .distantPast) }
      .prefix(excess)
    guard replaced.count == excess else { throw StoreError.limitReached(.jobs) }
    guard try clients[client]?.renewManifest(stored.artifact.id, at: now) == true else {
      throw StoreError.unknownArtifact
    }
    try jobDirectory.save(stored, at: now)
    for old in replaced {
      // The new job is stored already. If this fails, the next submission tries again.
      try? remove(old.job.id)
    }
    return stored
  }

  /// A job of this client. For the job of another client, the answer is the same as for none.
  public func job(_ id: JobID, of client: ClientID) throws(StoreError) -> StoredJob {
    guard let stored = jobDirectory.records[id], stored.client == client else { throw .unknownJob }
    return stored
  }

  /// The jobs of this client in the order of their submission.
  public func jobs(of client: ClientID) -> [StoredJob] {
    Self.sorted(jobDirectory.records.values.filter { $0.client == client })
  }

  static func sorted(_ jobs: some Sequence<StoredJob>) -> [StoredJob] {
    jobs.sorted {
      // Two jobs seldom have the same date, and making the text takes longer than all the rest.
      $0.submittedAt == $1.submittedAt
        ? $0.id.description < $1.id.description : $0.submittedAt < $1.submittedAt
    }
  }

  public func cancel(_ id: JobID, of client: ClientID) throws -> Job.CancellationDecision {
    // The job may end while the request is on its way.
    if try job(id, of: client).isFinished { return .tooLate }
    return try update(id) { try $0.requestCancellation() }
  }

  /// The job and what comes with it. The results go first, so that none is left without its job.
  private func remove(_ job: JobID) throws {
    try results.remove(job)
    try jobDirectory.remove(job)
  }

  private func artifactsInUse(by client: ClientID) -> Set<ContentDigest> {
    Set(
      jobDirectory.records.values.filter { $0.client == client && !$0.isFinished }
        .map(\.artifact.id))
  }

  /// The results of a job of this client.
  public func report(of id: JobID, client: ClientID) throws -> OpenFile {
    try open(.report, of: try job(id, of: client).id)
  }

  /// What the tests of a job of this client printed.
  public func log(of id: JobID, client: ClientID) throws -> OpenFile {
    try open(.log, of: try job(id, of: client).id)
  }

  private func open(_ kind: JobResults.Kind, of job: JobID) throws -> OpenFile {
    guard let file = try results.open(kind, of: job) else { throw StoreError.noResults }
    return file
  }

  // MARK: Results from a runner

  /// The job of this attempt, if the runner still has something to say about it.
  func job(_ reference: AttemptReference, of runner: RunnerID) throws(StoreError) -> StoredJob {
    guard let stored = jobDirectory.records[reference.job],
      let attempt = stored.attempt, attempt.number == reference.number, attempt.runner == runner,
      stored.acceptsResults(at: now())
    else { throw .unknownJob }
    return stored
  }

  func saveReport(
    _ report: TestReport, of reference: AttemptReference, from runner: RunnerID
  ) throws {
    let data = try APICoding.encode(report)
    guard data.count <= limits.reportBytes else { throw StoreError.limitReached(.resultSize) }
    let stored = try job(reference, of: runner)
    // A late report never replaces earlier data (ADR-0002).
    if stored.isFinished, try results.open(.report, of: stored.id) != nil { return }
    try reserveResults(Int64(data.count))
    try results.write(data, of: stored.id, at: now())
  }

  /// Receives what the tests printed. The caller must end a body that is too slow.
  func saveLog<Body: AsyncSequence & Sendable>(
    size: Int64, of reference: AttemptReference, from runner: RunnerID, body: Body
  ) async throws where Body.Element: DataProtocol & Sendable {
    guard (0...limits.logBytes).contains(size) else { throw StoreError.limitReached(.resultSize) }
    let client = try job(reference, of: runner).client
    guard arrivingLogs.insert(reference.job).inserted else {
      throw StoreError.limitReached(.uploads)
    }
    defer { arrivingLogs.remove(reference.job) }
    try reserveResults(size)
    // Other uploads have to know about it before it arrives.
    reservedBytes += size
    defer { reservedBytes -= size }
    let temporary = results.temporaryFile()
    do {
      _ = try await Self.receive(body, digest: nil, size: size, path: temporary.path, now: now)
      // The job may have ended or disappeared in the meantime.
      let stored = try job(reference, of: runner)
      if stored.isFinished, try results.open(.log, of: stored.id) != nil {
        results.discard(temporaryName: temporary.name)
        return
      }
      try results.publishLog(temporaryName: temporary.name, of: stored.id)
      removeOldLogs(of: client)
    } catch {
      results.discard(temporaryName: temporary.name)
      throw error
    }
  }

  /// Keeps the space for the output of old tests small. The results themselves stay.
  ///
  /// A late log can belong to an old job. Then it goes, and not the log of a newer one.
  private func removeOldLogs(of client: ClientID) {
    let jobs = jobDirectory.records.values.filter { $0.client == client && $0.attempt != nil }
      .sorted { ($0.finishedAt ?? .distantFuture) > ($1.finishedAt ?? .distantFuture) }
    for old in jobs.dropFirst(limits.client.logs) {
      // The next log tries again.
      try? results.remove(.log, of: old.id)
    }
  }

  private func reserveResults(_ bytes: Int64) throws {
    guard try freeBytes() - reservedBytes - bytes >= limits.freeBytes else {
      throw StoreError.limitReached(.freeSpace)
    }
  }

  // MARK: Jobs for the queue and the runners

  /// The jobs of all clients in the order of their submission. Never pass them on to a client.
  public func allJobs() -> [StoredJob] {
    Self.sorted(jobDirectory.records.values)
  }

  /// The same without an order.
  var records: some Collection<StoredJob> { jobDirectory.records.values }

  func record(_ id: JobID) -> StoredJob? { jobDirectory.records[id] }

  /// Changes a job and stores the result before it returns.
  ///
  /// If the change or the storage fails, the job stays as it was. This does not check who asks, so
  /// use it only for the queue and the runners.
  public func update<Result: Sendable>(
    _ id: JobID, _ change: @Sendable (inout Job) throws -> Result
  ) throws -> Result {
    guard let before = jobDirectory.records[id] else { throw StoreError.unknownJob }
    var stored = before
    let result = try change(&stored.job)
    guard stored != before else { return result }
    let now = now()
    stored.recordChange(from: before.job.state, at: now)
    if stored.isFinished, !before.isFinished {
      // The user may want to submit the job again, so its artifact is not old yet. A failure only
      // shortens that time, and must not keep the job from ending.
      _ = try? clients[stored.client]?.renewManifest(stored.artifact.id, at: now)
    }
    if stored.job.state == .queued {
      // The next attempt starts from the beginning. Its results must not mix with these.
      try results.remove(id)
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

    /// Long enough to look at the results of last month. Artifacts can be sent again, and only
    /// changed files travel.
    public static let standard = Expiry(
      jobs: 30 * 24 * 60 * 60, manifests: 7 * 24 * 60 * 60, files: 24 * 60 * 60)
  }

  /// Deletes what is older than the given periods and no longer needed.
  ///
  /// It continues after a failure and throws the first one at the end.
  public func expire(_ expiry: Expiry) throws {
    let now = now()
    var firstError: (any Error)?
    for (id, stored) in jobDirectory.records {
      guard let finishedAt = stored.finishedAt,
        now.timeIntervalSince(finishedAt) > expiry.jobs
      else { continue }
      do { try remove(id) } catch { firstError = firstError ?? error }
    }
    for client in clients.keys {
      let error = clients[client]?.expire(
        manifestsBefore: now.addingTimeInterval(-expiry.manifests),
        filesBefore: now.addingTimeInterval(-expiry.files),
        inUse: artifactsInUse(by: client))
      firstError = firstError ?? error ?? nil
    }
    if let firstError { throw firstError }
  }
}
