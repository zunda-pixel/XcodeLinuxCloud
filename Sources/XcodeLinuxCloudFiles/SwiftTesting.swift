import Foundation

/// Finds tests that go-ios would leave out without a word (issue #51).
package enum SwiftTesting {
  /// Whether a program or library in the bundle uses the library of Swift Testing.
  ///
  /// Looks for the name of the library, which stands in every file that is linked to it. A file that
  /// contains the name for another reason is refused too, which is the safe side.
  package static func isUsed(byTestBundle path: String) throws -> Bool {
    let name = Array("/Testing.framework/Testing".utf8)
    for file in try FileDescriptor.names(in: path)
    where try FileDescriptor.kind(of: path + "/" + file) == .file {
      let content = try FileDescriptor.openForReading(path + "/" + file)
      var rest: [UInt8] = []
      while true {
        let part = try content.read(upTo: 1 << 20)
        if part.isEmpty { break }
        // The name can lie across the border of two parts.
        rest += part
        if Data(rest).range(of: Data(name)) != nil { return true }
        rest = rest.suffix(name.count - 1)
      }
    }
    return false
  }
}
