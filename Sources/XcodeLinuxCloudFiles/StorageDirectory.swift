import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// A directory in which new files appear completely or not at all (ADR-0008).
package struct StorageDirectory: Sendable {
  package let url: URL
  private let descriptor: OpenDirectory

  private static let temporaryPrefix = "tmp-"

  /// Stays open, so that running out of descriptors cannot stop a change halfway.
  private final class OpenDirectory: Sendable {
    let descriptor: FileDescriptor

    init(_ path: String) throws {
      descriptor = try FileDescriptor.openDirectory(path)
    }
  }

  /// Creates the directory if it is missing and removes temporary files that a crash left behind.
  ///
  /// - Parameter cleansUp: `false` if somebody else could be writing to the directory.
  package init(_ url: URL, cleansUp: Bool = true) throws {
    self.url = url
    let path = url.path(percentEncoded: false)
    guard mkdir(path, 0o700) == 0 || errno == EEXIST else {
      throw SystemError("Creating the directory \(path)")
    }
    descriptor = try OpenDirectory(path)
    // Also for a directory that exists. The last run may have ended just before it did this, and
    // from here on others learn what the directory contains.
    try descriptor.descriptor.synchronize()
    let parent = url.deletingLastPathComponent().path(percentEncoded: false)
    try FileDescriptor.openDirectory(parent).synchronize()
    // Anybody else who can write here could replace a file after it was checked.
    let status = try descriptor.descriptor.status()
    guard status.st_uid == geteuid(), status.st_mode & 0o077 == 0 else {
      throw StorageError.unsafeDirectory(path)
    }
    guard cleansUp else { return }
    for name in try names(where: { $0.hasPrefix(Self.temporaryPrefix) }) { try remove(name) }
  }

  package func path(_ name: String) -> String {
    url.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false)
  }

  /// The names of all files except temporary ones.
  package func names() throws -> [String] {
    try names { !$0.hasPrefix(Self.temporaryPrefix) }
  }

  private func names(where isIncluded: (String) -> Bool) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))
      .filter(isIncluded).sorted()
  }

  package func temporaryName() -> String {
    Self.temporaryPrefix + UUID().uuidString.lowercased()
  }

  /// Gives a finished temporary file its final name, replacing an older file.
  package func publish(_ temporaryName: String, as name: String) throws {
    guard rename(path(temporaryName), path(name)) == 0 else {
      throw SystemError("Renaming a file")
    }
    do {
      try descriptor.descriptor.synchronize()
    } catch {
      // The new file is visible, but may not survive. Memory and disk could disagree from here on,
      // so an error is not enough. The next start reads what is really there.
      fatalError("The state of \(url.path(percentEncoded: false)) is unknown: \(error)")
    }
  }

  package func write(_ data: Data, to name: String, at date: Date) throws {
    let temporaryName = temporaryName()
    do {
      let file = try FileDescriptor.create(path(temporaryName))
      try file.write(data)
      try file.setModificationDate(date)
      try file.synchronize()
      try publish(temporaryName, as: name)
    } catch {
      try? remove(temporaryName)
      throw error
    }
  }

  package func read(_ name: String) throws -> Data {
    let file = try FileDescriptor.openForReading(path(name))
    var data = Data()
    while true {
      let part = try file.read(upTo: 1 << 16)
      if part.isEmpty { return data }
      data.append(contentsOf: part)
    }
  }

  package func synchronize() throws {
    try descriptor.descriptor.synchronize()
  }

  package func remove(_ name: String) throws {
    guard unlink(path(name)) == 0 || errno == ENOENT else {
      throw SystemError("Deleting a file")
    }
  }
}
