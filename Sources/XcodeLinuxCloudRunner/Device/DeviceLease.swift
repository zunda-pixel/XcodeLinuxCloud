import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// Remembers which apps a job may have installed, also after a crash of this program (ADR-0002).
///
/// Only one process can hold the leases of a directory.
public final class DeviceLeases: Sendable {
  private let directory: StorageDirectory
  private let lock: DirectoryLock

  struct Lease: Codable, Hashable {
    var bundles: [BundleIdentifier]
    /// The names of the programs in the apps. Their processes must be gone in the end.
    var executables: Set<String>
    /// The processes that ran before the job, so they do not belong to it.
    var processesBefore: Set<Int>
    /// Until this is true, the iPhone could still finish an installation that was stopped here.
    var isInstalled = false
  }

  /// - Parameter directory: A private directory that survives a restart of the PC.
  public init(directory: URL) throws {
    self.directory = try StorageDirectory(directory, cleansUp: false)
    lock = try DirectoryLock(in: self.directory)
  }

  private func name(_ udid: String) throws -> String {
    guard !udid.isEmpty, udid.utf8.allSatisfy({ isalnum(Int32($0)) != 0 || $0 == 0x2D }) else {
      throw GoIOS.Problem.failed("The identifier of the iPhone looks wrong")
    }
    return "lease-\(udid).json"
  }

  func lease(of udid: String) throws -> Lease? {
    let name = try name(udid)
    guard try FileDescriptor.exists(directory.path(name)) else { return nil }
    let data = try directory.read(name)
    do { return try JSONDecoder().decode(Lease.self, from: data) } catch {
      // The name of the file contains the identifier of the iPhone.
      throw GoIOS.Problem.failed(
        """
        The file of the earlier job in \(directory.url.path(percentEncoded: false)) is damaged. \
        Remove the apps of that job from the iPhone, and then delete the file
        """)
    }
  }

  /// Returns only after the lease is on the disk, so call this before the first installation.
  func take(_ lease: Lease, of udid: String) throws {
    try directory.write(try JSONEncoder().encode(lease), to: try name(udid), at: Date())
  }

  func release(_ udid: String) throws {
    try directory.remove(try name(udid))
    try directory.synchronize()
  }
}
