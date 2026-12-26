import Crypto
import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// The files and manifests of one client.
struct ClientArtifacts {
  struct File {
    let size: Int64
    /// When the client last uploaded this file or tried to.
    var lastUse: Date
    /// Whether this process has seen the content. A file from an earlier run could be damaged.
    var isVerified: Bool
  }

  struct Manifest {
    let digests: Set<ContentDigest>
    let size: Int64
    /// When the client last sent this manifest, or when a job last used it.
    var lastUse: Date

    init(_ content: ArtifactManifest, size: Int64, lastUse: Date) {
      digests = Set(content.files.map(\.sha256))
      self.size = size
      self.lastUse = lastUse
    }
  }

  private let fileDirectory: StorageDirectory
  private let manifestDirectory: StorageDirectory
  private(set) var files: [ContentDigest: File] = [:]
  private(set) var manifests: [ContentDigest: Manifest] = [:]
  /// Manifests that were damaged or incomplete at the start, and are gone now.
  private(set) var droppedManifests: [ContentDigest: DroppedArtifact.Reason] = [:]
  private(set) var runningUploads = 0
  /// How often each file is being uploaded now.
  private var pendingFiles: [ContentDigest: Int] = [:]
  /// The space on the disk, including announced uploads.
  private(set) var usedBytes: Int64 = 0

  init(_ url: URL) throws {
    _ = try StorageDirectory(url)
    fileDirectory = try StorageDirectory(url.appending(path: "files"))
    manifestDirectory = try StorageDirectory(url.appending(path: "manifests"))
    for name in try fileDirectory.names() {
      let (digest, size, date) = try Self.properties(of: name, in: fileDirectory)
      files[digest] = File(size: size, lastUse: date, isVerified: false)
      usedBytes += Self.cost(size)
    }
    for name in try manifestDirectory.names() {
      let (digest, size, date) = try Self.properties(of: name, in: manifestDirectory)
      // The limits for uploads may have changed since, so they do not apply here.
      let problem: DroppedArtifact.Reason
      do {
        let content = try ArtifactManifest(
          untrusted: Self.read(name, in: manifestDirectory), id: digest, limits: .none)
        let missing = missingFiles(of: content)
        if missing.isEmpty {
          manifests[digest] = Manifest(content, size: size, lastUse: date)
          usedBytes += Self.cost(size)
          continue
        }
        problem = .missingFiles(missing)
      } catch ArtifactManifest.Rejection.unknownFormatVersion(let version) {
        // A newer coordinator wrote it, so it is not damaged.
        throw StoreError.unknownFormatVersion(manifestDirectory.path(name), version)
      } catch let error as ArtifactManifest.Rejection {
        problem = .damaged(error)
      }
      // The client can send it again. Refusing to start would stop everybody.
      try manifestDirectory.remove(name)
      droppedManifests[digest] = problem
    }
  }

  /// A failure to read says nothing about the content, so it must not look like damage.
  private static func read(_ name: String, in directory: StorageDirectory) throws -> Data {
    do {
      return try directory.read(name)
    } catch {
      throw StoreError.unreadableFile(directory.path(name), reason: String(describing: error))
    }
  }

  private static func properties(
    of name: String, in directory: StorageDirectory
  ) throws -> (ContentDigest, Int64, Date) {
    let path = directory.path(name)
    guard let digest = ContentDigest(hexadecimal: name) else {
      throw StoreError.unreadableFile(path, reason: "The name is not a digest")
    }
    let status: stat
    do {
      status = try FileDescriptor.openForReading(path).status()
    } catch {
      throw StoreError.unreadableFile(path, reason: String(describing: error))
    }
    #if canImport(Darwin)
      let time = status.st_mtimespec
    #else
      let time = status.st_mtim
    #endif
    let date = Date(
      timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
    return (digest, Int64(status.st_size), date)
  }

  /// The space that a file really takes. Counting only its content would make small files free.
  static func cost(_ size: Int64) -> Int64 {
    let block: Int64 = 4096
    return max(1, (size + block - 1) / block) * block
  }

  // MARK: Reservations

  mutating func reserve(_ bytes: Int64) {
    usedBytes += bytes
  }

  mutating func release(_ bytes: Int64) {
    usedBytes -= bytes
  }

  mutating func beginUpload() {
    runningUploads += 1
  }

  mutating func endUpload() {
    runningUploads -= 1
  }

  mutating func beginFile(_ digest: ContentDigest) {
    pendingFiles[digest, default: 0] += 1
  }

  mutating func endFile(_ digest: ContentDigest) {
    let count = pendingFiles[digest, default: 0]
    pendingFiles[digest] = count > 1 ? count - 1 : nil
  }

  /// The number of files after all running uploads, if this one is added.
  func fileCount(adding digest: ContentDigest) -> Int {
    var new = pendingFiles.keys.filter { files[$0] == nil }.count
    if files[digest] == nil, pendingFiles[digest] == nil { new += 1 }
    return files.count + new
  }

  // MARK: Files

  func path(of digest: ContentDigest) -> String {
    fileDirectory.path(digest.hexadecimal)
  }

  /// Records that the client still wants a file, so that it does not expire soon.
  mutating func touchFile(_ digest: ContentDigest, at date: Date) throws {
    try FileDescriptor.openForReading(path(of: digest)).setModificationDate(date)
    files[digest]?.lastUse = date
  }

  mutating func markVerified(_ digest: ContentDigest) {
    files[digest]?.isVerified = true
  }

  mutating func removeFile(_ digest: ContentDigest) throws {
    guard let file = files[digest] else { return }
    try fileDirectory.remove(digest.hexadecimal)
    files[digest] = nil
    usedBytes -= Self.cost(file.size)
  }

  func temporaryFile() -> (name: String, path: String) {
    let name = fileDirectory.temporaryName()
    return (name, fileDirectory.path(name))
  }

  func discard(temporaryName: String) {
    // A leftover file is removed at the next start, so a failure here loses nothing.
    try? fileDirectory.remove(temporaryName)
  }

  /// Keeps an upload. Its reservation becomes the space of the file.
  mutating func publish(
    temporaryName: String, as digest: ContentDigest, size: Int64, at date: Date
  ) throws {
    try fileDirectory.publish(temporaryName, as: digest.hexadecimal)
    files[digest] = File(size: size, lastUse: date, isVerified: true)
  }

  // MARK: Manifests

  func missingFiles(of content: ArtifactManifest) -> Set<ContentDigest> {
    Set(content.files.filter { files[$0.sha256]?.size != $0.size }.map(\.sha256))
  }

  /// Whether the manifest is known and all of its files are here.
  func isComplete(_ id: ContentDigest) -> Bool {
    manifests[id]?.digests.allSatisfy { files[$0] != nil } == true
  }

  /// Keeps files from expiring. Returns their paths, whose dates the caller must set on the disk.
  mutating func keepFiles(_ digests: Set<ContentDigest>, at date: Date) -> [String] {
    digests.map {
      files[$0]?.lastUse = date
      return path(of: $0)
    }
  }

  /// Keeps a manifest whose files are all here. Its reservation becomes its space.
  mutating func accept(
    _ content: ArtifactManifest, data: Data, id: ContentDigest, at date: Date
  ) throws {
    try manifestDirectory.write(data, to: id.hexadecimal, at: date)
    manifests[id] = Manifest(content, size: Int64(data.count), lastUse: date)
  }

  /// Keeps a manifest from expiring. Returns `false` if there is none, or if it has disappeared.
  mutating func renewManifest(_ id: ContentDigest, at date: Date) throws -> Bool {
    guard let manifest = manifests[id] else { return false }
    let path = manifestDirectory.path(id.hexadecimal)
    do {
      try FileDescriptor.openForReading(path).setModificationDate(date)
    } catch let error as SystemError where error.code == ENOENT {
      // Forget it, so that the client can send it again.
      manifests[id] = nil
      usedBytes -= Self.cost(manifest.size)
      return false
    }
    manifests[id]?.lastUse = date
    return true
  }

  func manifestData(_ id: ContentDigest) throws -> Data {
    guard manifests[id] != nil else { throw StoreError.unknownArtifact }
    return try manifestDirectory.read(id.hexadecimal)
  }

  func open(_ file: ContentDigest, in id: ContentDigest) throws -> OpenFile {
    guard manifests[id]?.digests.contains(file) == true, let size = files[file]?.size else {
      throw StoreError.unknownArtifact
    }
    return OpenFile(
      handle: try FileDescriptor.openForReading(path(of: file)).takeHandle(), size: size)
  }

  /// Makes room for another manifest. Returns `false` if every one is in use.
  mutating func removeOldestManifest(except inUse: Set<ContentDigest>) throws -> Bool {
    let oldest = manifests.filter { !inUse.contains($0.key) }
      .min { $0.value.lastUse < $1.value.lastUse }
    guard let (id, manifest) = oldest else { return false }
    try manifestDirectory.remove(id.hexadecimal)
    manifests[id] = nil
    usedBytes -= Self.cost(manifest.size)
    return true
  }

  /// Deletes what is old and unused. Continues after an error and returns the first one.
  mutating func expire(
    manifestsBefore manifestDate: Date, filesBefore fileDate: Date, inUse: Set<ContentDigest>
  ) -> (any Error)? {
    var firstError: (any Error)?
    for (id, manifest) in manifests
    where manifest.lastUse < manifestDate && !inUse.contains(id) {
      do {
        try manifestDirectory.remove(id.hexadecimal)
        manifests[id] = nil
        usedBytes -= Self.cost(manifest.size)
      } catch {
        firstError = firstError ?? error
      }
    }
    let listed = manifests.values.reduce(into: Set()) { $0.formUnion($1.digests) }
    for (digest, file) in files where file.lastUse < fileDate && !listed.contains(digest) {
      do { try removeFile(digest) } catch { firstError = firstError ?? error }
    }
    return firstError
  }
}

/// An artifact that was damaged when the coordinator started, and is gone now.
public struct DroppedArtifact: Hashable, Sendable {
  public enum Reason: Hashable, Sendable {
    case damaged(ArtifactManifest.Rejection)
    case missingFiles(Set<ContentDigest>)
  }

  public let artifact: ArtifactKey
  public let reason: Reason
}

/// A stored file that stays readable even if it expires in the meantime.
public struct OpenFile: Sendable {
  public let handle: FileHandle
  public let size: Int64
}

extension ArtifactManifest.Limits {
  fileprivate static let none = Self(
    manifestBytes: .max, fileCount: .max, fileBytes: .max, totalBytes: .max)
}
