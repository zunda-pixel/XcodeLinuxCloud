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

    let bundleName = try Self.testBundleName(target["TestBundlePath"])
    // For a UI test, go-ios derives the module from the file name instead of reading it. The names
    // differ if the target has a hyphen or a space, and nobody has checked what happens then.
    if isUITest, let module = target["ProductModuleName"]?.string, module != bundleName {
      throw .unsupportedSetting("ProductModuleName")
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
    case "TestHostBundleIdentifier", "TestBundlePath", "ProductModuleName", "UITargetAppPath":
      guard value.string != nil else { throw .invalidValue(name) }
    case "OnlyTestIdentifiers", "SkipTestIdentifiers", "CommandLineArguments":
      guard let items = value.array, items.allSatisfy({ $0.string != nil }) else {
        throw .invalidValue(name)
      }
      if name == "CommandLineArguments", items.compactMap(\.string).contains(where: hasPlaceholder)
      {
        throw .unsupportedSetting(name)
      }
    case "IsUITestBundle":
      guard case .boolean = value else { throw .invalidValue(name) }

    // go-ios passes the first two only to the runner of a UI test, and the third to no app at all.
    case "EnvironmentVariables", "TestingEnvironmentVariables", "UITargetAppEnvironmentVariables":
      guard let variables = value.dictionary, variables.values.allSatisfy({ $0.string != nil })
      else { throw .invalidValue(name) }
      let isPassedOn = isUITest && name != "UITargetAppEnvironmentVariables"
      for (variable, content) in variables.sorted(by: { $0.key < $1.key }) {
        let content = content.string ?? ""
        guard isPassedOn ? canPassOn(variable, content) : isSetByXcode(variable, content) else {
          throw .unsupportedSetting("\(name).\(variable)")
        }
      }

    // Dropping these does not change what a test does.
    case "BlueprintName", "BlueprintProviderName", "BlueprintProviderRelativePath",
      "BundleIdentifiersForCrashReportEmphasis", "ClangProfileDataDirectoryPath",
      "DefaultTestExecutionTimeAllowance", "DependentProductPaths", "DiagnosticCollectionPolicy",
      "IsAppHostedTestBundle", "IsXCTRunnerHostedTestBundle", "MaximumTestExecutionTimeAllowance",
      "ParallelizationEnabled", "PreferredScreenCaptureFormat",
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

  /// Whether go-ios can give this variable to the runner of a UI test without breaking it.
  private static func canPassOn(_ name: String, _ value: String) -> Bool {
    // go-ios lets these replace its own values, without which the runner cannot start.
    guard !["DYLD_", "XCTest", "XCInject"].contains(where: name.hasPrefix) else { return false }
    return !hasPlaceholder(value)
  }

  /// Whether the value refers to a directory on the Mac. go-ios passes it on without replacing it.
  private static func hasPlaceholder(_ value: String) -> Bool {
    ["__TESTROOT__", "__TESTHOST__", "__TESTBUNDLE__", "__PLATFORMS__", "__DERIVEDDATA__"]
      .contains(where: value.contains)
  }

  /// Whether Xcode adds this variable to every test by itself.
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

  /// Reads the name in `__TESTHOST__/PlugIns/Name.xctest`, the only place where go-ios looks.
  private static func testBundleName(_ value: PropertyListValue?) throws(Refusal) -> String {
    let prefix = "__TESTHOST__/PlugIns/"
    let suffix = ".xctest"
    guard let string = value?.string, string.hasPrefix(prefix), string.hasSuffix(suffix) else {
      throw .invalidValue("TestBundlePath")
    }
    let file = String(string.dropFirst(prefix.count))
    let name = String(file.dropLast(suffix.count))
    guard !name.isEmpty, !file.utf8.contains(UInt8(ascii: "/")),
      (try? RelativePath(file)) != nil
    else { throw .invalidValue("TestBundlePath") }
    return name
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
