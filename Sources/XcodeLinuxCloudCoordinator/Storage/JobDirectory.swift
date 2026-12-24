import Foundation
import XcodeLinuxCloudCore

/// All jobs, in memory and as one file each.
struct JobDirectory {
  static let formatVersion = 1

  private let directory: StorageDirectory
  private(set) var jobs: [JobID: StoredJob] = [:]

  private struct Version: Decodable {
    let formatVersion: Int
  }

  private struct Content: Codable {
    let formatVersion: Int
    let job: StoredJob
  }

  init(_ url: URL) throws {
    directory = try StorageDirectory(url)
    for name in try directory.names() {
      let path = directory.path(name)
      let stored: StoredJob
      do {
        stored = try Self.decode(directory.read(name), path: path)
      } catch let error as StoreError {
        throw error
      } catch {
        throw StoreError.unreadableFile(path, reason: String(describing: error))
      }
      guard Self.name(stored.job.id) == name else {
        throw StoreError.unreadableFile(path, reason: "The name does not match the job")
      }
      jobs[stored.job.id] = stored
    }
  }

  static func decode(_ data: Data, path: String) throws -> StoredJob {
    let decoder = JSONDecoder()
    // Read the version first. Another version may have other fields.
    let version = try decoder.decode(Version.self, from: data).formatVersion
    guard version == formatVersion else {
      throw StoreError.unknownFormatVersion(path, version)
    }
    return try decoder.decode(Content.self, from: data).job
  }

  static func encode(_ stored: StoredJob) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(Content(formatVersion: formatVersion, job: stored))
  }

  /// Stores the job on disk first, so that memory never holds a change that a crash would undo.
  mutating func save(_ stored: StoredJob, at date: Date) throws {
    try directory.write(Self.encode(stored), to: Self.name(stored.job.id), at: date)
    jobs[stored.job.id] = stored
  }

  mutating func remove(_ id: JobID) throws {
    try directory.remove(Self.name(id))
    jobs[id] = nil
  }

  private static func name(_ id: JobID) -> String { "\(id).json" }
}
