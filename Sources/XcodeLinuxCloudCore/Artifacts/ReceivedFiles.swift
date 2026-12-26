import Foundation

/// The checks that need the content of the artifact, not only its manifest.
extension ArtifactManifest {
  /// What the receiver measured while it read a file.
  public struct Measurement: Hashable, Sendable {
    public var size: Int64
    public var sha256: ContentDigest

    public init(size: Int64, sha256: ContentDigest) {
      self.size = size
      self.sha256 = sha256
    }
  }

  /// The names of an app that decide whether it conflicts with an installed one.
  public struct AppNames: Hashable, Sendable {
    public let bundleIdentifier: BundleIdentifier
    /// The `CFBundleName`, which go-ios uses to find the app under a UI test.
    public let bundleName: String?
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

  /// Checks the `Info.plist` of an app to install and returns the names in it.
  public func appNames(
    infoPlist data: Data, of bundle: Bundle
  ) throws(ContentProblem) -> AppNames {
    let content = try? PropertyListValue(untrusted: data).dictionary
    guard let identifier = content?["CFBundleIdentifier"]?.string else {
      throw .unreadableInfoPlist(bundle.path)
    }
    guard identifier.utf8.elementsEqual(bundle.bundleIdentifier.string.utf8) else {
      throw .bundleIdentifierMismatch(bundle.path)
    }
    // Once the app is installed, go-ios puts all of this into its list of apps, as JSON. A name of
    // another type or a number that JSON does not know would make the whole list useless, and with it
    // every attempt to remove the app.
    let name = content?["CFBundleName"]
    guard name == nil || name?.string != nil, content?.values.allSatisfy(\.isFinite) == true else {
      throw .unreadableInfoPlist(bundle.path)
    }
    return AppNames(bundleIdentifier: bundle.bundleIdentifier, bundleName: name?.string)
  }
}
