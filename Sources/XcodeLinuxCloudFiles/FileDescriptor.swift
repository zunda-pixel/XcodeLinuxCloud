import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

package struct SystemError: Error, CustomStringConvertible {
  package let operation: String
  package let code: Int32

  package init(_ operation: String, code: Int32 = errno) {
    self.operation = operation
    self.code = code
  }

  package var description: String { "\(operation) failed: \(String(cString: strerror(code)))" }
}

/// An open file or directory that is closed when the value ends.
///
/// `FileHandle` can neither create a file exclusively nor refuse to follow a link.
package struct FileDescriptor: ~Copyable {
  fileprivate let number: Int32

  deinit {
    close(number)
  }

  /// Creates a file that only this user can read. Fails if anything has that name already.
  package static func create(
    _ path: String, isExecutable: Bool = false
  ) throws -> FileDescriptor {
    try open(
      path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode: isExecutable ? 0o700 : 0o600)
  }

  /// Opens a regular file and nothing else. A pipe would block, and a link could lead anywhere.
  package static func openForReading(_ path: String) throws -> FileDescriptor {
    let file = try open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard try file.status().st_mode & S_IFMT == S_IFREG else {
      throw SystemError("Opening a regular file", code: EINVAL)
    }
    return file
  }

  package static func exists(_ path: String) throws -> Bool {
    var status = stat()
    if lstat(path, &status) == 0 { return true }
    guard errno == ENOENT else { throw SystemError("Looking for a file") }
    return false
  }

  /// Resolves links and `..` like the system does. `URL` resolves `..` before it looks for links.
  package static func realPath(_ path: String) throws -> String {
    guard let result = realpath(path, nil) else { throw SystemError("Looking for a file") }
    defer { free(result) }
    guard let path = String(validatingCString: result) else {
      throw SystemError("Reading a file name", code: EILSEQ)
    }
    return path
  }

  package enum Kind: Sendable {
    case file, directory
    /// A link, a pipe, a socket, or a device.
    case other
  }

  package static func kind(of path: String) throws -> Kind {
    var status = stat()
    guard lstat(path, &status) == 0 else { throw SystemError("Looking for a file") }
    return switch status.st_mode & S_IFMT {
    case S_IFREG: .file
    case S_IFDIR: .directory
    default: .other
    }
  }

  /// The names in a directory. Fails if one is not valid UTF-8, because no string could name it.
  package static func names(in directory: String) throws -> [String] {
    guard let stream = opendir(directory) else { throw SystemError("Opening a directory") }
    defer { closedir(stream) }
    var names: [String] = []
    while true {
      errno = 0
      guard let entry = readdir(stream) else {
        guard errno == 0 else { throw SystemError("Reading a directory") }
        return names.sorted()
      }
      // `FileManager` replaces the invalid bytes, and the result names no file or another one.
      let name = withUnsafeBytes(of: &entry.pointee.d_name) {
        String(validatingCString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
      }
      guard let name else { throw SystemError("Reading a file name", code: EILSEQ) }
      if name != "." && name != ".." { names.append(name) }
    }
  }

  /// Returns the owner of a directory that nobody else can change, and of the socket in it.
  ///
  /// - Parameter othersMayEnter: `false` if nobody else may even reach the socket.
  package static func owner(
    ofDirectory directory: String, containingSocket socket: String, othersMayEnter: Bool = false
  ) throws -> uid_t {
    let status = try openDirectory(directory).status()
    guard status.st_mode & (othersMayEnter ? 0o022 : 0o077) == 0 else {
      throw SystemError("Trusting a directory that others can use", code: EPERM)
    }
    var socketStatus = stat()
    guard lstat(socket, &socketStatus) == 0 else { throw SystemError("Looking for the socket") }
    guard socketStatus.st_mode & S_IFMT == S_IFSOCK, socketStatus.st_uid == status.st_uid else {
      throw SystemError("Trusting the socket", code: EPERM)
    }
    return status.st_uid
  }

  package static func openDirectory(_ path: String) throws -> FileDescriptor {
    try open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
  }

  /// Opens or creates the file and locks it until the value ends. Returns `nil` if another process
  /// holds the lock.
  package static func lock(_ path: String) throws -> FileDescriptor? {
    let file = try open(path, O_RDWR | O_CREAT | O_NOFOLLOW)
    if flock(file.number, LOCK_EX | LOCK_NB) == 0 { return file }
    guard errno == EWOULDBLOCK else { throw SystemError("Locking a file") }
    return nil
  }

  private static func open(
    _ path: String, _ flags: Int32, mode: mode_t = 0o600
  ) throws -> FileDescriptor {
    #if canImport(Darwin)
      let number = Darwin.open(path, flags | O_CLOEXEC, mode)
    #else
      let number = Glibc.open(path, flags | O_CLOEXEC, mode)
    #endif
    guard number >= 0 else { throw SystemError("Opening a file") }
    return FileDescriptor(number: number)
  }

  package borrowing func status() throws -> stat {
    var status = stat()
    guard fstat(number, &status) == 0 else { throw SystemError("Reading the status of a file") }
    return status
  }

  package borrowing func write(_ data: some DataProtocol) throws {
    for region in data.regions {
      try region.withUnsafeBytes { buffer in
        var rest = buffer[...]
        while !rest.isEmpty {
          let part = UnsafeRawBufferPointer(rebasing: rest)
          #if canImport(Darwin)
            let count = Darwin.write(number, part.baseAddress, part.count)
          #else
            let count = Glibc.write(number, part.baseAddress, part.count)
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

  /// Reads the next part of the file. Returns an empty value at the end.
  package borrowing func read(upTo size: Int) throws -> [UInt8] {
    try [UInt8](unsafeUninitializedCapacity: size) { buffer, initializedCount in
      while true {
        #if canImport(Darwin)
          let count = Darwin.read(number, buffer.baseAddress, size)
        #else
          let count = Glibc.read(number, buffer.baseAddress, size)
        #endif
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw SystemError("Reading a file") }
        initializedCount = count
        return
      }
    }
  }

  package borrowing func setModificationDate(_ date: Date) throws {
    let seconds = date.timeIntervalSince1970.rounded(.down)
    let nanoseconds = (date.timeIntervalSince1970 - seconds) * 1_000_000_000
    let time = timespec(tv_sec: Int(seconds), tv_nsec: Int(nanoseconds))
    guard futimens(number, [time, time]) == 0 else { throw SystemError("Dating a file") }
  }

  /// Writes everything to the disk. For a directory, that means the names in it.
  package borrowing func synchronize() throws {
    guard fsync(number) == 0 else { throw SystemError("Flushing a file") }
  }

  /// Gives up the descriptor to a `FileHandle`, which closes it.
  package consuming func takeHandle() -> FileHandle {
    let number = number
    discard self
    return FileHandle(fileDescriptor: number, closeOnDealloc: true)
  }
}
