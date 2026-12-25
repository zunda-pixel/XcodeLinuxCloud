/// Keeps other processes from using a directory for as long as this object exists.
package final class DirectoryLock: Sendable {
  private let file: FileDescriptor

  package init(in directory: StorageDirectory) throws {
    guard let file = try FileDescriptor.lock(directory.path("lock")) else {
      throw StorageError.alreadyInUse
    }
    self.file = file
  }
}
