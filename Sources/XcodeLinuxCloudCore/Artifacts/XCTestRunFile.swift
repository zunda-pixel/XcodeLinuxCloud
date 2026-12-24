import Foundation

/// The one test target of an `.xctestrun` file, after checking that go-ios runs it as asked.
///
/// go-ios v1.3.2 silently drops most settings (ADR-0005). The Mac and the runner both read the file
/// through this type, so both refuse the same files.
public struct XCTestRunFile: Hashable, Sendable {
  public let targetName: String?
  public let isUITest: Bool
  public let testHost: BundleIdentifier
  /// Relative to the artifact, like all paths here.
  public let testHostPath: RelativePath
  /// The app that a UI test controls. A UI test can also work without one.
  public let uiTargetAppPath: RelativePath?

  public enum Refusal: Error, Hashable, Sendable {
    case malformed
    case unsupportedFormatVersion(Int)
    case notExactlyOneTarget(Int)
    /// go-ios would ignore this setting, and the tests could behave differently.
    case unsupportedSetting(String)
    /// This project does not know what the setting does.
    case unknownSetting(String)
    case invalidValue(String)
    /// The file names an app that the manifest does not install.
    case appNotInArtifact(String)
  }

  /// - Parameters:
  ///   - data: The content of the file.
  ///   - manifest: The artifact that contains the file.
  public init(_ data: Data, in manifest: ArtifactManifest) throws(Refusal) {
    guard let root = try? PropertyListValue(untrusted: data).dictionary else { throw .malformed }

    let target = try Self.onlyTarget(in: root)
    let isUITest = target["IsUITestBundle"] == .boolean(true)
    for (name, value) in target.sorted(by: { $0.key < $1.key }) {
      try Self.check(name, value, isUITest: isUITest)
    }

    guard let host = target["TestHostBundleIdentifier"]?.string.flatMap(BundleIdentifier.init)
    else { throw .invalidValue("TestHostBundleIdentifier") }
    let hostPath = try Self.path(target["TestHostPath"], "TestHostPath", manifest)
    guard manifest.bundles.contains(.init(path: hostPath, bundleIdentifier: host)) else {
      throw .appNotInArtifact("TestHostBundleIdentifier")
    }

    var appPath: RelativePath?
    if let value = target["UITargetAppPath"], !value.isEmpty {
      let path = try Self.path(value, "UITargetAppPath", manifest)
      guard manifest.bundles.contains(where: { $0.path == path }) else {
        throw .appNotInArtifact("UITargetAppPath")
      }
      appPath = path
    }

    targetName = target["BlueprintName"]?.string
    self.isUITest = isUITest
    testHost = host
    testHostPath = hostPath
    uiTargetAppPath = appPath
  }

  private static let metadataKey = "__xctestrun_metadata__"

  private static func onlyTarget(
    in root: [String: PropertyListValue]
  ) throws(Refusal) -> [String: PropertyListValue] {
    guard case .integer(let version) = root[metadataKey]?.dictionary?["FormatVersion"] else {
      throw .malformed
    }
    let targets: [PropertyListValue]
    switch version {
    case 1:
      targets = root.filter { $0.key != metadataKey }.map(\.value)
    case 2:
      let known = [
        metadataKey, "CodeCoverageBuildableInfos", "ContainerInfo", "TestConfigurations",
        "TestPlan",
      ]
      if let name = root.keys.sorted().first(where: { !known.contains($0) }) {
        throw .unknownSetting(name)
      }
      guard let configurations = root["TestConfigurations"]?.array else { throw .malformed }
      var found: [PropertyListValue] = []
      for configuration in configurations {
        guard let content = configuration.dictionary, let targets = content["TestTargets"]?.array
        else { throw .malformed }
        if let name = content.keys.sorted().first(where: { !["Name", "TestTargets"].contains($0) })
        {
          throw .unknownSetting(name)
        }
        found += targets
      }
      targets = found
    default:
      throw .unsupportedFormatVersion(version)
    }
    guard targets.count == 1 else { throw .notExactlyOneTarget(targets.count) }
    guard let target = targets[0].dictionary else { throw .malformed }
    return target
  }

  private static func check(
    _ name: String, _ value: PropertyListValue, isUITest: Bool
  ) throws(Refusal) {
    switch name {
    // go-ios uses these.
    case "TestHostBundleIdentifier", "TestBundlePath", "UITargetAppPath":
      guard value.string != nil else { throw .invalidValue(name) }
    case "OnlyTestIdentifiers", "SkipTestIdentifiers", "CommandLineArguments":
      guard let items = value.array, items.allSatisfy({ $0.string != nil }) else {
        throw .invalidValue(name)
      }
    case "IsUITestBundle":
      guard case .boolean = value else { throw .invalidValue(name) }

    // go-ios uses these only for UI tests.
    case "EnvironmentVariables", "TestingEnvironmentVariables", "UITargetAppEnvironmentVariables":
      guard let variables = value.dictionary, variables.values.allSatisfy({ $0.string != nil })
      else { throw .invalidValue(name) }
      guard !isUITest else { break }
      for (variable, content) in variables.sorted(by: { $0.key < $1.key })
      where !isSetByXcode(variable, content.string ?? "") {
        throw .unsupportedSetting("\(name).\(variable)")
      }

    // Dropping these does not change what a test does.
    case "BlueprintName", "BlueprintProviderName", "BlueprintProviderRelativePath",
      "BundleIdentifiersForCrashReportEmphasis", "ClangProfileDataDirectoryPath",
      "DefaultTestExecutionTimeAllowance", "DependentProductPaths", "DiagnosticCollectionPolicy",
      "IsAppHostedTestBundle", "IsXCTRunnerHostedTestBundle", "MaximumTestExecutionTimeAllowance",
      "ParallelizationEnabled", "PreferredScreenCaptureFormat", "ProductModuleName",
      "SystemAttachmentLifetime", "TestHostPath", "ToolchainsSettingValue",
      "UserAttachmentLifetime":
      break

    // Dropping these is harmless only while they have their default value.
    case "TestLanguage", "TestRegion", "UITargetAppCommandLineArguments":
      guard value.isEmpty else { throw .unsupportedSetting(name) }
    case "TestTimeoutsEnabled":
      guard value == .boolean(false) else { throw .unsupportedSetting(name) }
    case "RunOrder":
      guard value == .integer(0) else { throw .unsupportedSetting(name) }

    default:
      throw .unknownSetting(name)
    }
  }

  /// Whether Xcode adds this variable to every unit test by itself.
  private static func isSetByXcode(_ name: String, _ value: String) -> Bool {
    switch name {
    case "APP_DISTRIBUTOR_ID_OVERRIDE": value == "com.apple.AppStore"
    case "OS_ACTIVITY_DT_MODE": value == "YES"
    case "SQLITE_ENABLE_THREAD_ASSERTIONS": value == "1"
    case "TERM": value == "dumb"
    case "XCInjectBundleInto": value == "unused"
    // Any other library, such as a sanitizer, changes how the tests run.
    case "DYLD_INSERT_LIBRARIES":
      value == "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib"
    default: false
    }
  }

  /// Resolves a path such as `__TESTROOT__/Debug-iphoneos/App.app`.
  private static func path(
    _ value: PropertyListValue?, _ name: String, _ manifest: ArtifactManifest
  ) throws(Refusal) -> RelativePath {
    let prefix = "__TESTROOT__/"
    guard let string = value?.string, string.utf8.starts(with: prefix.utf8) else {
      throw .invalidValue(name)
    }
    let rest = String(decoding: string.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    do {
      // Xcode replaces __TESTROOT__ with the directory of the .xctestrun file.
      return try manifest.xctestrun.parent?.appending(rest) ?? RelativePath(rest)
    } catch {
      throw .invalidValue(name)
    }
  }
}
