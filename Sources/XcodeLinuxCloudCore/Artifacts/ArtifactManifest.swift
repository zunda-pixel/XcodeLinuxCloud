import Foundation

/// Describes the files of an artifact (ADR-0003).
///
/// ``init(untrusted:id:limits:)`` is the only way to read a manifest from another host. A value of
/// this type always follows the rules that need no other file.
public struct ArtifactManifest: Hashable, Sendable {
  public static let formatVersion = 1

  public let kind: Kind
  public let files: [File]
  public let xctestrun: RelativePath
  /// The apps to install, in order.
  public let bundles: [Bundle]
  public let xcodeVersion: String
  public let sdkVersion: String
  public let minimumIOSVersion: Version

  public enum Kind: String, Hashable, Sendable, Codable {
    case iOSDeviceTests = "ios-device-tests"
  }

  public struct File: Hashable, Sendable, Codable {
    public let path: RelativePath
    public let size: Int64
    public let sha256: ContentDigest
    public let isExecutable: Bool

    public init(path: RelativePath, size: Int64, sha256: ContentDigest, isExecutable: Bool) {
      self.path = path
      self.size = size
      self.sha256 = sha256
      self.isExecutable = isExecutable
    }
  }

  public struct Bundle: Hashable, Sendable, Codable {
    public let path: RelativePath
    public let bundleIdentifier: BundleIdentifier

    public init(path: RelativePath, bundleIdentifier: BundleIdentifier) {
      self.path = path
      self.bundleIdentifier = bundleIdentifier
    }
  }

  public struct Limits: Hashable, Sendable {
    public var manifestBytes: Int
    public var fileCount: Int
    public var fileBytes: Int64
    public var totalBytes: Int64

    public init(manifestBytes: Int, fileCount: Int, fileBytes: Int64, totalBytes: Int64) {
      self.manifestBytes = manifestBytes
      self.fileCount = fileCount
      self.fileBytes = fileBytes
      self.totalBytes = totalBytes
    }

    /// Enough for the tests of one app. The client uses them too, so that it notices early.
    public static let standard = Limits(
      manifestBytes: 8 << 20, fileCount: 20_000, fileBytes: 2 << 30, totalBytes: 4 << 30)
  }

  public enum Rejection: Error, Hashable, Sendable {
    case manifestTooLarge
    case digestMismatch
    case malformed
    case unknownFormatVersion(Int)
    case unsafePath(RelativePath.Problem)
    case tooManyFiles
    case invalidSize(RelativePath)
    case totalTooLarge
    /// Two paths name the same file, or one file would have to be a directory for the other.
    case conflictingPaths(RelativePath, RelativePath)
    case missingXCTestRun
    case noBundles
    case duplicateBundle(RelativePath)
    /// The path is not a directory of the artifact whose name ends in `.app`.
    case notAnAppBundle(RelativePath)
  }

  public init(
    kind: Kind, files: [File], xctestrun: RelativePath, bundles: [Bundle], xcodeVersion: String,
    sdkVersion: String, minimumIOSVersion: Version, limits: Limits
  ) throws(Rejection) {
    self.kind = kind
    self.files = files
    self.xctestrun = xctestrun
    self.bundles = bundles
    self.xcodeVersion = xcodeVersion
    self.sdkVersion = sdkVersion
    self.minimumIOSVersion = minimumIOSVersion
    try checkSizes(limits)
    try checkPathConflicts()
    try checkBundles()
  }

  /// Reads a manifest that another host sent.
  ///
  /// - Parameter id: The digest that names the artifact, such as the one in the job.
  public init(
    untrusted data: Data, id: ContentDigest, limits: Limits
  ) throws(Rejection) {
    // Check the size before the parser sees the data.
    guard data.count <= limits.manifestBytes else { throw .manifestTooLarge }
    guard ContentDigest(of: data) == id else { throw .digestMismatch }

    let content: Content
    do {
      let decoder = JSONDecoder()
      // Read the version first. Another version may have other fields.
      let version = try decoder.decode(FormatVersion.self, untrusted: data).formatVersion
      guard version == Self.formatVersion else { throw Rejection.unknownFormatVersion(version) }
      content = try decoder.decode(Content.self, from: data)
    } catch let rejection as Rejection {
      throw rejection
    } catch let problem as RelativePath.Problem {
      throw .unsafePath(problem)
    } catch {
      throw .malformed
    }
    try self.init(
      kind: content.kind, files: content.files, xctestrun: content.xctestrun,
      bundles: content.bundles, xcodeVersion: content.xcodeVersion,
      sdkVersion: content.sdkVersion, minimumIOSVersion: content.minimumIOSVersion, limits: limits)
  }

  /// Returns the bytes to send and the digest that identifies them.
  public func encoded() throws -> (data: Data, id: ContentDigest) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(
      Content(
        formatVersion: Self.formatVersion, kind: kind, files: files, xctestrun: xctestrun,
        bundles: bundles, xcodeVersion: xcodeVersion, sdkVersion: sdkVersion,
        minimumIOSVersion: minimumIOSVersion))
    return (data, ContentDigest(of: data))
  }

  private struct FormatVersion: Decodable {
    let formatVersion: Int
  }

  private struct Content: Codable {
    let formatVersion: Int
    let kind: Kind
    let files: [File]
    let xctestrun: RelativePath
    let bundles: [Bundle]
    let xcodeVersion: String
    let sdkVersion: String
    let minimumIOSVersion: Version
  }

  private func checkSizes(_ limits: Limits) throws(Rejection) {
    guard files.count <= limits.fileCount else { throw .tooManyFiles }
    var remaining = limits.totalBytes
    for file in files {
      guard (0...limits.fileBytes).contains(file.size) else { throw .invalidSize(file.path) }
      // Subtract from the limit instead of adding up, because a sum of sizes could overflow.
      guard file.size <= remaining else { throw .totalTooLarge }
      remaining -= file.size
    }
  }

  private func checkPathConflicts() throws(Rejection) {
    // Sorted with "/" before every other byte, a file comes directly before the files that would
    // lie below it. Comparing neighbors is then enough. No path contains a zero byte.
    let sorted =
      files
      .map { file in
        (key: file.path.collisionKey.map { $0 == UInt8(ascii: "/") ? 0 : $0 }, path: file.path)
      }
      .sorted { $0.key.lexicographicallyPrecedes($1.key) }
    for (first, second) in zip(sorted, sorted.dropFirst())
    where second.key.starts(with: first.key) {
      if second.key.count == first.key.count || second.key[first.key.count] == 0 {
        throw .conflictingPaths(first.path, second.path)
      }
    }
  }

  private func checkBundles() throws(Rejection) {
    let paths = Set(files.map(\.path))
    guard paths.contains(xctestrun) else { throw .missingXCTestRun }
    guard !bundles.isEmpty else { throw .noBundles }
    var seenPaths: Set<RelativePath> = []
    var seenIdentifiers: Set<BundleIdentifier> = []
    for bundle in bundles {
      guard seenPaths.insert(bundle.path).inserted,
        seenIdentifiers.insert(bundle.bundleIdentifier).inserted
      else { throw .duplicateBundle(bundle.path) }
      // An app for a device keeps its `Info.plist` at the top. Its presence among the files also
      // shows that the bundle is a directory, because no file can lie below another file.
      guard bundle.path.hasName(endingIn: ".app"),
        let infoPlist = try? bundle.path.appending("Info.plist"), paths.contains(infoPlist)
      else { throw .notAnAppBundle(bundle.path) }
    }
  }
}
