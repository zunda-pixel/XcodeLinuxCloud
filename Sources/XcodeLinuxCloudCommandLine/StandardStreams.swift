import Foundation
import XcodeLinuxCloudClient

/// Call this before anything else opens a file.
package func prepareStreams() {
  // A reader that ends early must not end a command in the middle of a change.
  signal(SIGPIPE, SIG_IGN)
  // If a standard stream is closed, the next file or connection would get its number, and messages
  // would end up there. Writing to a stream opened like this fails, which `show` notices.
  for stream in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] where fcntl(stream, F_GETFD) == -1 {
    _ = open("/dev/null", O_RDONLY)
  }
}

/// Prints a result at once, also if the output is not a terminal.
///
/// Ends the command if that is not possible. A script would otherwise take a missing result for an
/// empty one.
///
/// - Parameter message: What the user must know even then.
package func show(_ text: String, otherwise message: String? = nil) {
  show(Data((text + "\n").utf8), otherwise: message)
}

/// Prints data as it is.
package func show(_ data: Data, otherwise message: String? = nil) {
  guard let error = write(data, to: STDOUT_FILENO) else { return }
  // Nothing is wrong if a reader such as `head` has seen enough, but the result is not complete.
  if error != EPIPE {
    warn("Error: The output cannot be written. \(String(cString: strerror(error)))")
  }
  if let message { warn(message) }
  exit(CommandStatus.internalError)
}

/// Prints a message for the user. There is nobody to tell if that fails.
package func warn(_ text: String) {
  _ = write(Data((text + "\n").utf8), to: STDERR_FILENO)
}

/// Returns the error, if there is one. `print` hides it, and `FileHandle` ends the process.
private func write(_ data: Data, to stream: Int32) -> Int32? {
  var rest = data[...]
  while !rest.isEmpty {
    let count = rest.withUnsafeBytes { Foundation.write(stream, $0.baseAddress, $0.count) }
    if count >= 0 {
      rest = rest.dropFirst(count)
    } else if errno == EAGAIN {
      wait(for: stream, Int16(POLLOUT))
    } else if errno != EINTR {
      return errno
    }
  }
  return nil
}

/// Reads the next part of standard input as soon as there is one. It is empty at the end.
///
/// `FileHandle` ends the process if the input cannot be read, or waits for a whole buffer.
package func readInput() throws -> [UInt8] {
  var buffer = [UInt8](repeating: 0, count: 4096)
  while true {
    let count = read(STDIN_FILENO, &buffer, buffer.count)
    if count >= 0 { return Array(buffer[..<count]) }
    switch errno {
    case EINTR: continue
    case EAGAIN: wait(for: STDIN_FILENO, Int16(POLLIN))
    case let error:
      throw UsageError("The input cannot be read. \(String(cString: strerror(error)))")
    }
  }
}

/// Another program can have changed the mode of a terminal or a pipe that it shares with this one.
private func wait(for stream: Int32, _ events: Int16) {
  var descriptor = pollfd(fd: stream, events: events, revents: 0)
  poll(&descriptor, 1, -1)
  // Some systems cannot wait for a terminal and return at once.
  if descriptor.revents & Int16(POLLNVAL) != 0 { usleep(10_000) }
}
