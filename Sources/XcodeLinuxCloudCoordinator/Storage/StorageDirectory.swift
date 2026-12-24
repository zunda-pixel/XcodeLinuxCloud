import Foundation

/// A directory in which new files appear completely or not at all (ADR-0008).
struct StorageDirectory: Sendable {
  let url: URL

  private static let temporaryPrefix = "tmp-"

  /// Creates the directory if it is missing and removes temporary files that a crash left behind.
  init(_ url: URL) throws {
    self.url = url
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    for name in try names(where: { $0.hasPrefix(Self.temporaryPrefix) }) { try remove(name) }
  }

  func path(_ name: String) -> String {
    url.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false)
  }

  /// The names of all files except temporary ones.
  func names() throws -> [String] {
    try names { !$0.hasPrefix(Self.temporaryPrefix) }
  }

  private func names(where isIncluded: (String) -> Bool) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))
      .filter(isIncluded).sorted()
  }

  func temporaryName() -> String {
    Self.temporaryPrefix + UUID().uuidString.lowercased()
  }

  /// Gives a finished temporary file its final name, replacing an older file.
  func publish(_ temporaryName: String, as name: String) throws {
    guard rename(path(temporaryName), path(name)) == 0 else {
      throw SystemError("Renaming a file")
    }
    try FileDescriptor.synchronizeDirectory(url.path(percentEncoded: false))
  }

  func write(_ data: Data, to name: String) throws {
    let temporaryName = temporaryName()
    do {
      let file = try FileDescriptor.create(path(temporaryName))
      try file.write(data)
      try file.synchronize()
      try publish(temporaryName, as: name)
    } catch {
      try? remove(temporaryName)
      throw error
    }
  }

  func read(_ name: String) throws -> Data {
    try Data(contentsOf: URL(filePath: path(name)))
  }

  func remove(_ name: String) throws {
    guard unlink(path(name)) == 0 || errno == ENOENT else {
      throw SystemError("Deleting a file")
    }
  }
}
