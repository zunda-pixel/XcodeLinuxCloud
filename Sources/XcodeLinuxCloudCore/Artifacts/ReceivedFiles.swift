import Foundation

/// The checks that need the content of the artifact, not only its manifest.
extension ArtifactManifest {
  /// What the receiver measured while it read a file.
  public struct Measurement: Hashable, Sendable {
    public var size: Int64
    public var sha256: SHA256Digest

    public init(size: Int64, sha256: SHA256Digest) {
      self.size = size
      self.sha256 = sha256
    }
  }

  public enum ContentProblem: Error, Hashable, Sendable {
    case missingFile(RelativePath)
    case unlistedFile(RelativePath)
    case sizeMismatch(RelativePath)
    case digestMismatch(RelativePath)
    case unreadableInfoPlist(RelativePath)
    /// The `Info.plist` has another bundle identifier than the manifest.
    case bundleIdentifierMismatch(RelativePath)
  }

  /// Checks that the received files are exactly the listed ones.
  public func check(_ received: [RelativePath: Measurement]) throws(ContentProblem) {
    for file in files {
      guard let measurement = received[file.path] else { throw .missingFile(file.path) }
      guard measurement.size == file.size else { throw .sizeMismatch(file.path) }
      guard measurement.sha256 == file.sha256 else { throw .digestMismatch(file.path) }
    }
    guard received.count != files.count else { return }
    let listed = Set(files.map(\.path))
    if let path = received.keys.first(where: { !listed.contains($0) }) {
      throw .unlistedFile(path)
    }
  }

  /// Checks the `Info.plist` of an app to install.
  public func check(infoPlist data: Data, of bundle: Bundle) throws(ContentProblem) {
    let content = try? PropertyListValue(untrusted: data).dictionary
    guard let identifier = content?["CFBundleIdentifier"]?.string else {
      throw .unreadableInfoPlist(bundle.path)
    }
    guard identifier.utf8.elementsEqual(bundle.bundleIdentifier.string.utf8) else {
      throw .bundleIdentifierMismatch(bundle.path)
    }
  }
}
