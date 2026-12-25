package enum StorageError: Error, Hashable, Sendable, CustomStringConvertible {
  /// Another process uses the same directory.
  case alreadyInUse
  /// Another user could change the files in this directory, or it belongs to somebody else.
  case unsafeDirectory(String)

  package var description: String {
    switch self {
    case .alreadyInUse: "Another process uses the same directory."
    case .unsafeDirectory(let path):
      "The directory \(path) belongs to somebody else, or others may enter it. Its mode must be 0700."
    }
  }
}
