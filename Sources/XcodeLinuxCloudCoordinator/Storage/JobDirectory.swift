import Foundation
import XcodeLinuxCloudCore

/// All jobs, in memory and as one file each.
struct JobDirectory {
  private let directory: StorageDirectory
  private(set) var jobs: [JobID: StoredJob] = [:]

  init(_ url: URL) throws {
    directory = try StorageDirectory(url)
    for name in try directory.names() {
      guard let stored = try? JSONDecoder().decode(StoredJob.self, from: directory.read(name)),
        Self.name(stored.job.id) == name
      else { throw StoreError.unreadableFile(directory.path(name)) }
      jobs[stored.job.id] = stored
    }
  }

  /// Stores the job on disk first, so that memory never holds a change that a crash would undo.
  mutating func save(_ stored: StoredJob) throws {
    try directory.write(JSONEncoder().encode(stored), to: Self.name(stored.job.id))
    jobs[stored.job.id] = stored
  }

  mutating func remove(_ id: JobID) throws {
    try directory.remove(Self.name(id))
    jobs[id] = nil
  }

  private static func name(_ id: JobID) -> String { "\(id).json" }
}
