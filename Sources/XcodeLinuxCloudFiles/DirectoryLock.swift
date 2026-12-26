/// Keeps other processes from using a directory for as long as this object exists.
package final class DirectoryLock: Sendable {
  private let file: FileDescriptor

  package convenience init(in directory: StorageDirectory) throws {
    try self.init(file: directory.path("lock"))
  }

  /// - Parameter file: Only this user may be able to create or replace it.
  package init(file: String) throws {
    guard let file = try FileDescriptor.lock(file) else {
      throw StorageError.alreadyInUse
    }
    self.file = file
  }
}
