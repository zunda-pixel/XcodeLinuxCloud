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
    let settings = try Self.naming(xctestrun) { try Self.read(root + "/" + name) }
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
    let testRun: XCTestRunFile
    do { testRun = try XCTestRunFile(settings, in: manifest) } catch {
      throw ProductsProblem.settings(error)
    }
    if try SwiftTesting.isUsed(byTestBundle: root + "/" + testRun.testBundlePath.string) {
      do { try testRun.checkForSwiftTesting() } catch { throw ProductsProblem.settings(error) }
    }
  }

  /// The directory of the `.xctestrun` file, to which all paths in the manifest belong.
  public var directory: URL { URL(filePath: root, directoryHint: .isDirectory) }

  func localPath(of path: RelativePath) -> String { root + "/" + path.string }

  private static func findTestRun(at url: URL) throws -> (root: String, name: String) {
    let suffix = ".xctestrun"
    // The user may choose a link. Only the products themselves must not contain one.
    let path: String
    do { path = try FileDescriptor.realPath(url.path(percentEncoded: false)) } catch let error
      as SystemError where [ENOENT, ENOTDIR].contains(error.code)
    { throw ProductsProblem.notFound }
    if try FileDescriptor.kind(of: path) != .directory {
      guard path.hasSuffix(suffix), let slash = path.lastIndex(of: "/") else {
        throw ProductsProblem.notExactlyOneTestRun(0)
      }
      return (String(path[..<slash]), String(path[path.index(after: slash)...]))
    }
    let names = try FileDescriptor.names(in: path).filter { $0.hasSuffix(suffix) }
    guard let name = names.first, names.count == 1 else {
      throw ProductsProblem.notExactlyOneTestRun(names.count)
    }
    return (path, name)
  }

  /// Adds the name of the file to an error of the system.
  fileprivate static func naming<Result>(
    _ path: RelativePath, _ operation: () throws -> Result
  ) throws -> Result {
    do { return try operation() } catch let error as SystemError {
      throw error.code == ENOENT
        ? ProductsProblem.missing(path) : ProductsProblem.unreadable(path, reason: "\(error)")
    }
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
      let infoPlist = try Products.path("\(path.string)/Info.plist")
      let data: Data
      do {
        data = try Products.naming(infoPlist) { try Products.read(root + "/" + infoPlist.string) }
      } catch ProductsProblem.missing { throw ProductsProblem.notForDevice(path) }
      let content = try? PropertyListValue(untrusted: data).dictionary
      if let platform = content?["DTPlatformName"]?.string, platform != "iphoneos" {
        throw ProductsProblem.notForDevice(path)
      }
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
    private var remainingBytes: Int64

    init(root: String, limits: ArtifactManifest.Limits) {
      self.root = root
      self.limits = limits
      remainingBytes = limits.totalBytes
    }

    mutating func addBundle(_ path: RelativePath) throws {
      guard path.hasName(endingIn: ".app") else {
        throw ProductsProblem.contents(.notAnAppBundle(path))
      }
      // A link in front of the bundle would lead somewhere else, too.
      var directory: RelativePath? = path
      while let current = directory {
        guard try kind(of: current) == .directory else { throw ProductsProblem.link(current) }
        directory = current.parent
      }
      try addContents(of: path)
    }

    private mutating func addContents(of directory: RelativePath) throws {
      let names = try Products.naming(directory) {
        try FileDescriptor.names(in: root + "/" + directory.string)
      }
      for name in names {
        let path = try Products.path("\(directory.string)/\(name)")
        switch try kind(of: path) {
        case .file: try addFile(path)
        case .directory: try addContents(of: path)
        case .other: throw ProductsProblem.link(path)
        }
      }
    }

    private func kind(of path: RelativePath) throws -> FileDescriptor.Kind {
      try Products.naming(path) { try FileDescriptor.kind(of: root + "/" + path.string) }
    }

    mutating func addFile(_ path: RelativePath) throws {
      guard files.count < limits.fileCount else { throw ProductsProblem.contents(.tooManyFiles) }
      let file = try Products.naming(path) { try measure(path) }
      remainingBytes -= file.size
      files.append(file)
    }

    private func measure(_ path: RelativePath) throws -> ArtifactManifest.File {
      let file = try FileDescriptor.openForReading(root + "/" + path.string)
      let status = try file.status()
      func check(_ size: Int64) throws {
        guard size <= limits.fileBytes else { throw ProductsProblem.contents(.invalidSize(path)) }
        guard size <= remainingBytes else { throw ProductsProblem.contents(.totalTooLarge) }
      }
      // Before the file is read, because that can take long.
      try check(Int64(status.st_size))
      var hash = SHA256()
      var size: Int64 = 0
      while true {
        let part = try file.read(upTo: 1 << 18)
        if part.isEmpty { break }
        size += Int64(part.count)
        // The file could be growing.
        try check(size)
        hash.update(data: part)
      }
      return .init(
        path: path, size: size, sha256: ContentDigest(hash.finalize()),
        isExecutable: status.st_mode & 0o100 != 0)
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
  case unreadable(RelativePath, reason: String)
  /// The app is for a simulator, for a Mac, or incomplete.
  case notForDevice(RelativePath)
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
    case .missing(let path): "\(path) does not exist, but the tests need it."
    case .unreadable(let path, let reason): "\(path) cannot be read. \(reason)."
    case .notForDevice(let path):
      "\(path) is not an app for an iPhone. Build for \"generic/platform=iOS\", not for a simulator."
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
      """
      The .xctestrun file has \(count) enabled test targets, but a job runs exactly one. Build with \
      a scheme or a test plan that contains one test target and one configuration.
      """
    case .swiftTesting(.selection):
      """
      The test bundle contains tests that use Swift Testing, and the .xctestrun file selects or skips \
      tests. The PC cannot do that with Swift Testing. Remove the selection from the test plan, or \
      move these tests to a target of their own.
      """
    case .swiftTesting(.arguments):
      """
      The test bundle contains tests that use Swift Testing, and the .xctestrun file has arguments for \
      the app. The PC cannot pass them on in this case.
      """
    case .swiftTesting(.uiTests):
      """
      The UI tests use Swift Testing, which is not supported yet. Use XCTest for them. Unit tests can \
      use Swift Testing.
      """
    case .unsupportedSetting("SkipTestIdentifiers"):
      """
      The scheme or test plan skips a single test, but it would run on the PC anyway. Skip its whole \
      class, or select the tests to run instead.
      """
    case .unsupportedSetting(let name):
      """
      The setting \(name) has no effect on the PC, so the tests could behave differently there. If \
      it is from your scheme or test plan, remove it. If Xcode added it by itself, this version does \
      not support your Xcode yet.
      """
    case .unknownSetting(let name):
      """
      The .xctestrun file has the setting \(name), which this version does not know. Your Xcode may \
      be newer than this version supports.
      """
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
    case .notAnAppBundle(let path): "\(path) is not an app."
    case .digestMismatch, .malformed, .unknownFormatVersion, .unsafePath, .missingXCTestRun,
      .noBundles:
      "The products cannot be described (\(rejection))."
    }
  }
}
