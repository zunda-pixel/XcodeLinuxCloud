/// Keeps other processes from using a directory for as long as this object exists.
final class DirectoryLock: Sendable {
  private let file: FileDescriptor

  init(in directory: StorageDirectory) throws {
    guard let file = try FileDescriptor.lock(directory.path("lock")) else {
      throw StoreError.alreadyInUse
    }
    self.file = file
  }
}
