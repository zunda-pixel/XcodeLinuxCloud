import Foundation
import XcodeLinuxCloudCore

/// The files and manifests of one client.
struct ClientArtifacts {
  struct File {
    let size: Int64
    /// When the client last uploaded this file or tried to.
    var lastUse: Date
  }

  struct Manifest {
    let digests: Set<ContentDigest>
    let size: Int64
    /// When the client last sent this manifest.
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
  /// The space that this client uses, including announced uploads.
  private(set) var usedBytes: Int64 = 0

  init(_ url: URL, limits: ArtifactManifest.Limits) throws {
    fileDirectory = try StorageDirectory(url.appending(path: "files"))
    manifestDirectory = try StorageDirectory(url.appending(path: "manifests"))
    for name in try fileDirectory.names() {
      let (digest, size, date) = try Self.properties(of: name, in: fileDirectory)
      files[digest] = File(size: size, lastUse: date)
      usedBytes += size
    }
    for name in try manifestDirectory.names() {
      let (digest, size, date) = try Self.properties(of: name, in: manifestDirectory)
      guard
        let content = try? ArtifactManifest(
          untrusted: manifestDirectory.read(name), id: digest, limits: limits)
      else { throw StoreError.unreadableFile(manifestDirectory.path(name)) }
      manifests[digest] = Manifest(content, size: size, lastUse: date)
      usedBytes += size
    }
  }

  private static func properties(
    of name: String, in directory: StorageDirectory
  ) throws -> (ContentDigest, Int64, Date) {
    let path = directory.path(name)
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    guard let digest = ContentDigest(hexadecimal: name),
      attributes[.type] as? FileAttributeType == .typeRegular,
      let size = (attributes[.size] as? NSNumber)?.int64Value,
      let date = attributes[.modificationDate] as? Date
    else { throw StoreError.unreadableFile(path) }
    return (digest, size, date)
  }

  mutating func reserve(_ size: Int64, maximum: Int64) throws(StoreError) {
    guard size >= 0, size <= maximum, usedBytes <= maximum - size else { throw .storageFull }
    usedBytes += size
  }

  mutating func release(_ size: Int64) {
    usedBytes -= size
  }

  /// Records that the client still wants a file, so that it does not expire soon. Returns `false`
  /// if there is no such file.
  mutating func touchFile(_ digest: ContentDigest, at date: Date) throws -> Bool {
    guard files[digest] != nil else { return false }
    try Self.setDate(date, of: digest, in: fileDirectory)
    files[digest]?.lastUse = date
    return true
  }

  /// Does the same for a manifest.
  mutating func touchManifest(_ id: ContentDigest, at date: Date) throws -> Bool {
    guard manifests[id] != nil else { return false }
    try Self.setDate(date, of: id, in: manifestDirectory)
    manifests[id]?.lastUse = date
    return true
  }

  private static func setDate(
    _ date: Date, of digest: ContentDigest, in directory: StorageDirectory
  ) throws {
    try FileManager.default.setAttributes(
      [.modificationDate: date], ofItemAtPath: directory.path(digest.hexadecimal))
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
    files[digest] = File(size: size, lastUse: date)
  }

  /// Keeps a manifest. Its reservation becomes the space of the manifest.
  mutating func accept(
    _ data: Data, id: ContentDigest, limits: ArtifactManifest.Limits, at date: Date
  ) throws {
    let content: ArtifactManifest
    do {
      content = try ArtifactManifest(untrusted: data, id: id, limits: limits)
    } catch {
      throw StoreError.manifestRejected(error)
    }
    let missing = Set(content.files.filter { files[$0.sha256]?.size != $0.size }.map(\.sha256))
    guard missing.isEmpty else { throw StoreError.missingFiles(missing) }
    try manifestDirectory.write(data, to: id.hexadecimal)
    manifests[id] = Manifest(content, size: Int64(data.count), lastUse: date)
  }

  func manifestData(_ id: ContentDigest) throws -> Data {
    guard manifests[id] != nil else { throw StoreError.unknownArtifact }
    return try manifestDirectory.read(id.hexadecimal)
  }

  /// The location of a file, if the artifact contains it.
  func location(of file: ContentDigest, in id: ContentDigest) throws(StoreError) -> URL {
    guard manifests[id]?.digests.contains(file) == true else { throw .unknownArtifact }
    return URL(filePath: fileDirectory.path(file.hexadecimal))
  }

  mutating func expire(
    manifestsBefore manifestDate: Date, filesBefore fileDate: Date, inUse: Set<ContentDigest>
  ) throws {
    for (id, manifest) in manifests
    where manifest.lastUse < manifestDate && !inUse.contains(id) {
      try manifestDirectory.remove(id.hexadecimal)
      manifests[id] = nil
      usedBytes -= manifest.size
    }
    let listed = manifests.values.reduce(into: Set()) { $0.formUnion($1.digests) }
    for (digest, file) in files where file.lastUse < fileDate && !listed.contains(digest) {
      try fileDirectory.remove(digest.hexadecimal)
      files[digest] = nil
      usedBytes -= file.size
    }
  }
}
