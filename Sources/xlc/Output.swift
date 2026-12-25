import Foundation
import XcodeLinuxCloudClient

/// Call this before anything else opens a file.
func prepareStreams() {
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
func show(_ text: String) {
  guard let error = write(text + "\n", to: STDOUT_FILENO) else { return }
  // Nothing is wrong if a reader such as `head` has seen enough, but the result is not complete.
  if error != EPIPE {
    warn("Error: The output cannot be written. \(String(cString: strerror(error)))")
  }
  exit(CommandStatus.internalError)
}

/// Prints a message for the user. There is nobody to tell if that fails.
func warn(_ text: String) {
  _ = write(text + "\n", to: STDERR_FILENO)
}

/// Returns the error, if there is one. `print` hides it, and `FileHandle` ends the process.
private func write(_ text: String, to stream: Int32) -> Int32? {
  var rest = Array(text.utf8)[...]
  while !rest.isEmpty {
    let count = rest.withUnsafeBytes { Foundation.write(stream, $0.baseAddress, $0.count) }
    if count >= 0 {
      rest = rest.dropFirst(count)
    } else if errno == EAGAIN {
      // Another program can have changed the mode of a terminal that it shares with this one.
      var descriptor = pollfd(fd: stream, events: Int16(POLLOUT), revents: 0)
      poll(&descriptor, 1, -1)
    } else if errno != EINTR {
      return errno
    }
  }
  return nil
}
