import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// What the runner sent about the end of a job: the results, and what the tests printed.
struct JobResults {
  private let directory: StorageDirectory

  enum Kind: String, CaseIterable {
    case report, log
  }

  /// Deletes the results of jobs that are gone.
  init(_ url: URL, jobs: some Collection<JobID>) throws {
    directory = try StorageDirectory(url)
    let known = Set(jobs.flatMap { job in Kind.allCases.map { Self.name($0, of: job) } })
    for name in try directory.names() where !known.contains(name) { try directory.remove(name) }
  }

  private static func name(_ kind: Kind, of job: JobID) -> String { "\(job).\(kind.rawValue)" }

  func write(_ report: Data, of job: JobID, at date: Date) throws {
    try directory.write(report, to: Self.name(.report, of: job), at: date)
  }

  func temporaryFile() -> (name: String, path: String) {
    let name = directory.temporaryName()
    return (name, directory.path(name))
  }

  func publishLog(temporaryName: String, of job: JobID) throws {
    try directory.publish(temporaryName, as: Self.name(.log, of: job))
  }

  func discard(temporaryName: String) { try? directory.remove(temporaryName) }

  /// Returns `nil` if the runner has not sent it.
  func open(_ kind: Kind, of job: JobID) throws -> OpenFile? {
    let path = directory.path(Self.name(kind, of: job))
    guard try FileDescriptor.exists(path) else { return nil }
    let file = try FileDescriptor.openForReading(path)
    let size = Int64(try file.status().st_size)
    return OpenFile(handle: file.takeHandle(), size: size)
  }

  func remove(_ job: JobID) throws { for kind in Kind.allCases { try remove(kind, of: job) } }

  func remove(_ kind: Kind, of job: JobID) throws {
    try directory.remove(Self.name(kind, of: job))
  }
}
