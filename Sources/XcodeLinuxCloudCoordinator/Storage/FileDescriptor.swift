import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

struct SystemError: Error, CustomStringConvertible {
  let operation: String
  let code: Int32

  init(_ operation: String, code: Int32 = errno) {
    self.operation = operation
    self.code = code
  }

  var description: String { "\(operation) failed: \(String(cString: strerror(code)))" }
}

/// An open file that is closed when the value ends.
///
/// `FileHandle` can neither create a file exclusively nor refuse to follow a link.
struct FileDescriptor: ~Copyable {
  fileprivate let number: Int32

  deinit {
    close(number)
  }

  /// Creates a file that only this user can read. Fails if anything has that name already.
  static func create(_ path: String) throws -> FileDescriptor {
    try open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW)
  }

  /// Opens or creates the file and locks it until the value ends. Returns `nil` if another process
  /// holds the lock.
  static func lock(_ path: String) throws -> FileDescriptor? {
    let file = try open(path, O_RDWR | O_CREAT | O_NOFOLLOW)
    if flock(file.number, LOCK_EX | LOCK_NB) == 0 { return file }
    guard errno == EWOULDBLOCK else { throw SystemError("Locking a file") }
    return nil
  }

  /// Flushes the entries of a directory, so that a new name survives a power failure.
  static func synchronizeDirectory(_ path: String) throws {
    try open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW).synchronize()
  }

  private static func open(_ path: String, _ flags: Int32) throws -> FileDescriptor {
    #if canImport(Darwin)
      let number = Darwin.open(path, flags | O_CLOEXEC, 0o600)
    #else
      let number = Glibc.open(path, flags | O_CLOEXEC, 0o600)
    #endif
    guard number >= 0 else { throw SystemError("Opening a file") }
    return FileDescriptor(number: number)
  }

  borrowing func write(_ data: some DataProtocol) throws {
    for region in data.regions {
      try region.withUnsafeBytes { buffer in
        var rest = buffer[...]
        while !rest.isEmpty {
          #if canImport(Darwin)
            let count = Darwin.write(
              number, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
          #else
            let count = Glibc.write(
              number, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
          #endif
          if count < 0 {
            if errno == EINTR { continue }
            throw SystemError("Writing a file")
          }
          rest = rest.dropFirst(count)
        }
      }
    }
  }

  borrowing func synchronize() throws {
    guard fsync(number) == 0 else { throw SystemError("Flushing a file") }
  }
}
