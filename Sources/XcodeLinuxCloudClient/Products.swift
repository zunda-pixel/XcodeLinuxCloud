import Crypto
import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// What `xcodebuild build-for-testing` left on this machine, and the manifest that describes the
/// part of it that the tests need (ADR-0003).
public struct Products: Sendable {
  public let manifest: ArtifactManifest
  private let root: String

  /// Reads and checks the products. The runner applies the same rules again.
  ///
  /// - Parameter url: The `.xctestrun` file, or a directory that contains exactly one.
  public init(at url: URL, limits: ArtifactManifest.Limits = .standard) throws {
    let (root, name) = try Self.findTestRun(at: url)
    self.root = root
    let xctestrun = try Self.path(name)
    let settings = try Self.read(root + "/" + name)
    let bundlePaths: [RelativePath]
    do { bundlePaths = try XCTestRunFile.bundlePaths(in: settings, at: xctestrun) } catch {
      throw ProductsProblem.settings(error)
    }

    var scanner = Scanner(root: root, limits: limits)
    try scanner.addFile(xctestrun)
    for path in bundlePaths { try scanner.addBundle(path) }

    let apps = try bundlePaths.map { try AppInfo($0, root: root) }
    // Only for people. Every app that Xcode built has them.
    let tools = apps.last
    guard let minimumIOSVersion = apps.compactMap(\.minimumIOSVersion).max() else {
      throw ProductsProblem.unreadableApp(bundlePaths[0])
    }
    do {
      manifest = try ArtifactManifest(
        kind: .iOSDeviceTests, files: scanner.files, xctestrun: xctestrun,
        bundles: apps.map(\.bundle), xcodeVersion: tools?.xcodeVersion ?? "unknown",
        sdkVersion: tools?.sdkVersion ?? "unknown", minimumIOSVersion: minimumIOSVersion,
        limits: limits)
    } catch { throw ProductsProblem.contents(error) }
    do { _ = try XCTestRunFile(settings, in: manifest) } catch {
      throw ProductsProblem.settings(error)
    }
  }

  func localPath(of path: RelativePath) -> String { root + "/" + path.string }

  private static func findTestRun(at url: URL) throws -> (root: String, name: String) {
    let suffix = ".xctestrun"
    guard try FileDescriptor.exists(url.path(percentEncoded: false)) else {
      throw ProductsProblem.notFound
    }
    if url.lastPathComponent.hasSuffix(suffix) {
      let root = url.deletingLastPathComponent().path(percentEncoded: false)
      return (root, url.lastPathComponent)
    }
    let root = url.path(percentEncoded: false)
    let names = try FileDescriptor.names(in: root).filter { $0.hasSuffix(suffix) }
    guard let name = names.first, names.count == 1 else {
      throw ProductsProblem.notExactlyOneTestRun(names.count)
    }
    return (root, name)
  }

  fileprivate static func path(_ string: String) throws -> RelativePath {
    do { return try RelativePath(string) } catch { throw ProductsProblem.unusableName(error) }
  }

  /// Reads a property list. The reader refuses larger ones.
  fileprivate static func read(_ path: String) throws -> Data {
    let file = try FileDescriptor.openForReading(path)
    var data = Data()
    while data.count <= PropertyListValue.maximumBytes {
      let part = try file.read(upTo: 1 << 16)
      if part.isEmpty { break }
      data.append(contentsOf: part)
    }
    return data
  }

  private struct AppInfo {
    let bundle: ArtifactManifest.Bundle
    let minimumIOSVersion: Version?
    let xcodeVersion: String?
    let sdkVersion: String?

    init(_ path: RelativePath, root: String) throws {
      let data = try Products.read("\(root)/\(path.string)/Info.plist")
      let content = try? PropertyListValue(untrusted: data).dictionary
      guard
        let identifier = content?["CFBundleIdentifier"]?.string.flatMap(BundleIdentifier.init)
      else { throw ProductsProblem.unreadableApp(path) }
      bundle = .init(path: path, bundleIdentifier: identifier)
      minimumIOSVersion = content?["MinimumOSVersion"]?.string.flatMap(Version.init)
      xcodeVersion = content?["DTXcode"]?.string
      sdkVersion = content?["DTPlatformVersion"]?.string
    }
  }

  /// Lists and measures files.
  private struct Scanner {
    let root: String
    let limits: ArtifactManifest.Limits
    private(set) var files: [ArtifactManifest.File] = []

    init(root: String, limits: ArtifactManifest.Limits) {
      self.root = root
      self.limits = limits
    }

    mutating func addBundle(_ path: RelativePath) throws {
      // A link in front of the bundle would lead somewhere else, too.
      var directory: RelativePath? = path
      while let current = directory {
        guard try kind(of: current) == .directory else { throw ProductsProblem.link(current) }
        directory = current.parent
      }
      try addContents(of: path)
    }

    private mutating func addContents(of directory: RelativePath) throws {
      for name in try FileDescriptor.names(in: root + "/" + directory.string) {
        let path = try Products.path("\(directory.string)/\(name)")
        switch try kind(of: path) {
        case .file: try addFile(path)
        case .directory: try addContents(of: path)
        case .other: throw ProductsProblem.link(path)
        }
      }
    }

    private func kind(of path: RelativePath) throws -> FileDescriptor.Kind {
      do { return try FileDescriptor.kind(of: root + "/" + path.string) } catch let error
        as SystemError where error.code == ENOENT
      { throw ProductsProblem.missing(path) }
    }

    mutating func addFile(_ path: RelativePath) throws {
      guard files.count < limits.fileCount else { throw ProductsProblem.contents(.tooManyFiles) }
      let file = try FileDescriptor.openForReading(root + "/" + path.string)
      let isExecutable = try file.status().st_mode & 0o100 != 0
      var hash = SHA256()
      var size: Int64 = 0
      while true {
        let part = try file.read(upTo: 1 << 18)
        if part.isEmpty { break }
        size += Int64(part.count)
        hash.update(data: part)
      }
      files.append(
        .init(
          path: path, size: size, sha256: ContentDigest(hash.finalize()),
          isExecutable: isExecutable))
    }
  }
}

/// Why the products cannot be sent. The user can solve most of these in Xcode.
public enum ProductsProblem: Error, Hashable, Sendable, CustomStringConvertible {
  /// Nothing is at the path that the user gave.
  case notFound
  case notExactlyOneTestRun(Int)
  case settings(XCTestRunFile.Refusal)
  case contents(ArtifactManifest.Rejection)
  /// The entry is neither a file nor a directory. A manifest cannot describe a link.
  case link(RelativePath)
  case missing(RelativePath)
  case unusableName(RelativePath.Problem)
  case unreadableApp(RelativePath)
  /// The file changed after the manifest was created, probably because of another build.
  case changed(RelativePath)

  public var description: String {
    switch self {
    case .notFound: "There is no such file or directory."
    case .notExactlyOneTestRun(0):
      """
      The directory contains no .xctestrun file. Build with "xcodebuild build-for-testing", and \
      give the directory "Build/Products" in the derived data.
      """
    case .notExactlyOneTestRun(let count):
      "The directory contains \(count) .xctestrun files. Give the path of one of them."
    case .settings(let refusal): Self.description(of: refusal)
    case .contents(let rejection): Self.description(of: rejection)
    case .link(let path):
      "\(path) is a link or a special file. Only files and directories can be sent."
    case .missing(let path): "The .xctestrun file needs \(path), which does not exist."
    case .unusableName(let problem): "The products contain a name that cannot be sent (\(problem))."
    case .unreadableApp(let path):
      "The Info.plist of \(path) cannot be used. It needs a bundle identifier and a minimum version."
    case .changed(let path): "\(path) changed during the upload. Wait for the build, and try again."
    }
  }

  private static func description(of refusal: XCTestRunFile.Refusal) -> String {
    switch refusal {
    case .malformed: "The .xctestrun file cannot be read."
    case .unsupportedFormatVersion(let version):
      "The .xctestrun file has the format \(version), which this version does not know."
    case .notExactlyOneTarget(let count):
      "The .xctestrun file has \(count) test targets. A job runs exactly one."
    case .unsupportedSetting(let name):
      """
      The tests use the setting \(name), which has no effect on the PC. They could behave \
      differently there. Remove it from the scheme or the test plan.
      """
    case .unknownSetting(let name):
      "The .xctestrun file has the setting \(name), which this version does not know."
    case .invalidValue(let name):
      "The value of \(name) in the .xctestrun file cannot be used."
    case .notInArtifact(let name):
      "\(name) in the .xctestrun file names something that is not in the products."
    }
  }

  private static func description(of rejection: ArtifactManifest.Rejection) -> String {
    switch rejection {
    case .tooManyFiles, .totalTooLarge, .manifestTooLarge: "The products are too large to be sent."
    case .invalidSize(let path): "\(path) is too large to be sent."
    case .conflictingPaths(let first, let second):
      "The names \(first) and \(second) are the same on some file systems."
    case .duplicateBundle(let path): "\(path) has the same bundle identifier as another app."
    case .notAnAppBundle(let path): "\(path) is not an app for a device."
    case .digestMismatch, .malformed, .unknownFormatVersion, .unsafePath, .missingXCTestRun,
      .noBundles:
      "The products cannot be described (\(rejection))."
    }
  }
}
