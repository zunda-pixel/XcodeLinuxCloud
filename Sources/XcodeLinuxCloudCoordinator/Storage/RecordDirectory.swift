import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// Something that is kept as one JSON file.
///
/// A new property must be optional, or need a new ``formatVersion``.
protocol DirectoryRecord: Codable, Sendable, Identifiable where ID: CustomStringConvertible {
  static var formatVersion: Int { get }
}

/// All records of one kind, in memory and as one file each.
struct RecordDirectory<Record: DirectoryRecord> {
  private let directory: StorageDirectory
  private(set) var records: [Record.ID: Record] = [:]

  private struct Version: Decodable {
    let formatVersion: Int
  }

  private struct Content: Codable {
    let formatVersion: Int
    let content: Record
  }

  init(_ url: URL) throws {
    directory = try StorageDirectory(url)
    for name in try directory.names() {
      let path = directory.path(name)
      let record: Record
      do {
        record = try Self.decode(directory.read(name), path: path)
      } catch let error as StoreError {
        throw error
      } catch {
        throw StoreError.unreadableFile(path, reason: String(describing: error))
      }
      guard Self.name(record.id) == name else {
        throw StoreError.unreadableFile(path, reason: "The name does not match the content")
      }
      records[record.id] = record
    }
  }

  static func decode(_ data: Data, path: String) throws -> Record {
    let decoder = JSONDecoder()
    // Read the version first. Another version may have other fields.
    let version = try decoder.decode(Version.self, from: data).formatVersion
    guard version == Record.formatVersion else {
      throw StoreError.unknownFormatVersion(path, version)
    }
    return try decoder.decode(Content.self, from: data).content
  }

  static func encode(_ record: Record) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(Content(formatVersion: Record.formatVersion, content: record))
  }

  /// Stores the record on disk first, so that memory never holds a change that a crash would undo.
  mutating func save(_ record: Record, at date: Date) throws {
    try directory.write(Self.encode(record), to: Self.name(record.id), at: date)
    records[record.id] = record
  }

  /// After a crash, the record may be back.
  mutating func remove(_ id: Record.ID) throws {
    try directory.remove(Self.name(id))
    records[id] = nil
  }

  /// Returns only when the record cannot come back after a crash. After an error, the record is
  /// still there, so that the caller can try again.
  mutating func removeForGood(_ id: Record.ID) throws {
    try directory.remove(Self.name(id))
    try directory.synchronize()
    records[id] = nil
  }

  private static func name(_ id: Record.ID) -> String { "\(id).json" }
}
