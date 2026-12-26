import Foundation

/// Finds tests that go-ios runs, but whose results it does not report completely (issue #51).
package enum SwiftTesting {
  /// Whether a program or library in the bundle contains or uses Swift Testing.
  ///
  /// Looks for the name of the library, which stands in every file that is linked to it, and for the
  /// section in which the compiler lists the tests. The section is there even if the library is part
  /// of the file. A file that contains one of these names for another reason counts too. Its run then
  /// has no results of Swift Testing, which is an error and never a success.
  package static func isUsed(byTestBundle path: String) throws -> Bool {
    let names = ["/Testing.framework/Testing", "__swift5_tests"].map { Data($0.utf8) }
    let overlap = names.map(\.count).max()! - 1
    for file in try FileDescriptor.names(in: path)
    where try FileDescriptor.kind(of: path + "/" + file) == .file {
      let content = try FileDescriptor.openForReading(path + "/" + file)
      var data = Data()
      while true {
        let part = try content.read(upTo: 1 << 20)
        if part.isEmpty { break }
        // A name can lie across the border of two parts.
        data = data.suffix(overlap) + part
        if names.contains(where: { data.range(of: $0) != nil }) { return true }
      }
    }
    return false
  }
}
