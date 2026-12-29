import Foundation

/// The one test target of an `.xctestrun` file, after checking that go-ios runs it as asked.
///
/// go-ios v1.3.2 silently drops most settings (ADR-0005). The Mac and the runner both read the file
/// through this type, so both refuse the same files.
///
/// The runner never gives the client's file to go-ios. It writes a new one with
/// ``contentForGoIOS(uiTargetAppName:)``, so that a difference between two readers cannot matter.
public struct XCTestRunFile: Hashable, Sendable {
  public let targetName: String?
  public let isUITest: Bool
  public let testHost: BundleIdentifier
  /// Relative to the artifact, like all paths here.
  public let testHostPath: RelativePath
  /// The app that a UI test controls. A UI test can also work without one.
  public let uiTargetAppPath: RelativePath?
  /// The name of the test bundle without its extension.
  public let testBundleName: String
  /// Empty if the user selected no tests, which means all of them.
  public let onlyTests: [String]
  public let skippedTests: [String]
  public let arguments: [String]
  /// The variables for the runner of a UI test. They can contain secrets, so never log them.
  public let environment: [String: String]
  /// What a failed assertion of XCTest means in a test written with Swift Testing.
  public let interopMode: String

  public enum Refusal: Error, Hashable, Sendable {
    case malformed
    case unsupportedFormatVersion(Int)
    case notExactlyOneTarget(Int)
    /// go-ios would ignore this setting, and the tests could behave differently.
    case unsupportedSetting(String)
    /// This project does not know what the setting does.
    case unknownSetting(String)
    case invalidValue(String)
    /// The file names an app or a test bundle that the artifact does not contain.
    case notInArtifact(String)
    /// The file cannot be used for tests written with Swift Testing.
    case swiftTesting(SwiftTestingLimit)
  }

  /// What does not work with Swift Testing yet (issue #51). go-ios says nothing about it.
  public enum SwiftTestingLimit: Hashable, Sendable {
    /// With selected tests, none of these tests runs. Tests to skip run anyway.
    case selection
    /// The command that can set ``XCTestRunFile/interopMode`` knows no arguments.
    case arguments
    /// Nobody has tried it.
    case uiTests
  }

  /// Checks the settings for a test bundle that uses Swift Testing.
  public func checkForSwiftTesting() throws(Refusal) {
    if isUITest { throw .swiftTesting(.uiTests) }
    guard onlyTests.isEmpty, skippedTests.isEmpty else { throw .swiftTesting(.selection) }
    guard arguments.isEmpty else { throw .swiftTesting(.arguments) }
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
    let hostPath = try Self.path(target["TestHostPath"], "TestHostPath", from: manifest.xctestrun)
    guard manifest.bundles.contains(.init(path: hostPath, bundleIdentifier: host)) else {
      throw .notInArtifact("TestHostBundleIdentifier")
    }

    let bundleName = try Self.testBundleName(target["TestBundlePath"])

    var appPath: RelativePath?
    if let value = target["UITargetAppPath"], !value.isEmpty {
      let path = try Self.path(value, "UITargetAppPath", from: manifest.xctestrun)
      guard manifest.bundles.contains(where: { $0.path == path }) else {
        throw .notInArtifact("UITargetAppPath")
      }
      appPath = path
    }

    guard let testBundle = try? hostPath.appending("PlugIns/\(bundleName).xctest/Info.plist"),
      manifest.files.contains(where: { $0.path == testBundle })
    else { throw .notInArtifact("TestBundlePath") }

    func strings(_ name: String) -> [String] {
      target[name]?.array?.compactMap(\.string) ?? []
    }
    func variables(_ name: String) -> [String: String] {
      target[name]?.dictionary?.compactMapValues(\.string) ?? [:]
    }
    testBundleName = bundleName
    onlyTests = strings("OnlyTestIdentifiers")
    skippedTests = strings("SkipTestIdentifiers")
    arguments = strings("CommandLineArguments")
    // go-ios merges both, and the second wins. It sets what Xcode adds to unit tests by itself.
    let merged =
      isUITest
      ? variables("EnvironmentVariables")
        .merging(variables("TestingEnvironmentVariables")) { $1 } : [:]
    // The rest belongs to Xcode's own diagnostics. go-ios would let some of it replace its values.
    environment = merged.filter { Self.canPassOn($0.key, $0.value) }
    // Older versions of Xcode do not write it. XCTest then uses the same value.
    interopMode = target["TestInteropMode"]?.string ?? "limited"
    targetName = target["BlueprintName"]?.string
    self.isUITest = isUITest
    testHost = host
    testHostPath = hostPath
    uiTargetAppPath = appPath
  }

  /// The directory of the test bundle.
  public var testBundlePath: RelativePath {
    get throws { try testHostPath.appending("PlugIns/\(testBundleName).xctest") }
  }

  /// The apps that the file needs, in the order in which they must be installed.
  ///
  /// A client needs them to create the manifest. It must check the file with ``init(_:in:)``
  /// afterwards.
  ///
  /// - Parameter path: The place of the file in the artifact.
  public static func bundlePaths(
    in data: Data, at path: RelativePath
  ) throws(Refusal) -> [RelativePath] {
    guard let root = try? PropertyListValue(untrusted: data).dictionary else { throw .malformed }
    let target = try onlyTarget(in: root)
    var paths: [RelativePath] = []
    if let value = target["UITargetAppPath"], !value.isEmpty {
      paths.append(try Self.path(value, "UITargetAppPath", from: path))
    }
    let host = try Self.path(target["TestHostPath"], "TestHostPath", from: path)
    if !paths.contains(host) { paths.append(host) }
    return paths
  }

  public enum EncodingProblem: Error, Hashable, Sendable {
    /// go-ios cannot find an app without a name, or with a name that looks like a path.
    case unusableAppName
  }

  /// Returns a new file with only the checked settings, for go-ios on the runner.
  ///
  /// - Parameter uiTargetAppName: The `CFBundleName` of the app at ``uiTargetAppPath``. go-ios
  ///   compares the file name in this setting with the names of the installed apps, so the name that
  ///   the client chose for the file must not appear here.
  public func contentForGoIOS(uiTargetAppName: String?) throws -> Data {
    var target: [String: PropertyListValue] = [
      "IsUITestBundle": .boolean(isUITest),
      "TestHostBundleIdentifier": .string(testHost.string),
      "TestBundlePath": .string("__TESTHOST__/PlugIns/\(testBundleName).xctest"),
      "CommandLineArguments": .array(arguments.map { .string($0) }),
      "EnvironmentVariables": .dictionary(environment.mapValues { .string($0) }),
    ]
    // go-ios takes an empty list literally and selects nothing.
    if !onlyTests.isEmpty {
      target["OnlyTestIdentifiers"] = .array(onlyTests.map { .string($0) })
    }
    if !skippedTests.isEmpty {
      target["SkipTestIdentifiers"] = .array(skippedTests.map { .string($0) })
    }
    if uiTargetAppPath != nil {
      guard let name = uiTargetAppName, !name.isEmpty, !name.utf8.contains(UInt8(ascii: "/")) else {
        throw EncodingProblem.unusableAppName
      }
      target["UITargetAppPath"] = .string("__TESTROOT__/\(name).app")
    }
    let configuration: [String: PropertyListValue] = [
      "Name": .string("Default"), "TestTargets": .array([.dictionary(target)]),
    ]
    let content = PropertyListValue.dictionary([
      Self.metadataKey: .dictionary(["FormatVersion": .integer(2)]),
      "TestConfigurations": .array([.dictionary(configuration)]),
    ])
    // Not with "PropertyListSerialization": in a program with a static Swift runtime, which is what
    // the owner installs, it cannot write arrays
    // (https://github.com/zunda-pixel/XcodeLinuxCloud/issues/71).
    let encoder = PropertyListEncoder()
    // XML would change a carriage return in an argument, and cannot hold other control characters.
    encoder.outputFormat = .binary
    return try encoder.encode(content)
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
        throw .unknownSetting(excerpt(name))
      }
      guard let configurations = root["TestConfigurations"]?.array else { throw .malformed }
      var found: [PropertyListValue] = []
      for configuration in configurations {
        guard let content = configuration.dictionary, let targets = content["TestTargets"]?.array
        else { throw .malformed }
        let known = ["IsEnabled", "Name", "TestTargets"]
        if let name = content.keys.sorted().first(where: { !known.contains($0) }) {
          throw .unknownSetting(excerpt(name))
        }
        switch content["IsEnabled"] {
        case nil, .boolean(true): found += targets
        case .boolean(false): break
        default: throw .invalidValue("IsEnabled")
        }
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
      // This could mean every test or none, so nobody should have to guess.
      if name == "OnlyTestIdentifiers", items.isEmpty { throw .invalidValue(name) }
      // Only whole classes are skipped. With go-ios, single tests run anyway (issue #50).
      if name == "SkipTestIdentifiers",
        items.compactMap(\.string).contains(where: { $0.contains("/") })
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
        guard isSetByXcode(variable, content) || isPassedOn && canPassOn(variable, content) else {
          throw .unsupportedSetting("\(name).\(excerpt(variable))")
        }
      }

    // Dropping these does not change what a test does.
    case "BlueprintName", "BlueprintProviderName", "BlueprintProviderRelativePath",
      "BundleIdentifiersForCrashReportEmphasis", "ClangProfileDataDirectoryPath",
      "DefaultTestExecutionTimeAllowance", "DependentProductPaths", "DiagnosticCollectionPolicy",
      "IsAppHostedTestBundle", "IsXCTRunnerHostedTestBundle", "MaximumTestExecutionTimeAllowance",
      "ParallelizationEnabled", "PreferredScreenCaptureFormat",
      "ProcessNamesForCrashReportCollection", "SystemAttachmentLifetime", "TestHostPath",
      "ToolchainsSettingValue", "UITargetAppMainThreadCheckerEnabled",
      "UITargetAppPerformanceAntipatternCheckerEnabled", "UserAttachmentLifetime":
      break

    // Dropping these is harmless only while they have their default value.
    case "TestLanguage", "TestRegion", "UITargetAppCommandLineArguments":
      guard value.isEmpty else { throw .unsupportedSetting(name) }
    case "InProcessParallelizationEnabled", "IsMemoryTaggingAddressSanitizerEnabled",
      "TestTimeoutsEnabled",
      "UseUITargetAppProvidedByTests":
      guard value == .boolean(false) else { throw .unsupportedSetting(name) }
    case "TestInteropMode":
      // Both report a failed `#expect` in an XCTest. They differ only for tests written with Swift
      // Testing, which get the mode in another way (ADR-0005).
      guard ["complete", "limited"].contains(value.string) else { throw .unsupportedSetting(name) }
    case "RunOrder":
      // A number is the place of the target among several ones. "random" shuffles the tests.
      guard case .integer = value else { throw .unsupportedSetting(name) }

    default:
      throw .unknownSetting(excerpt(name))
    }
  }

  /// Whether go-ios can give this variable to the runner of a UI test without breaking it.
  private static func canPassOn(_ name: String, _ value: String) -> Bool {
    // go-ios lets the first three replace its own values, without which the runner cannot start.
    guard !["DYLD_", "XCTest", "XCInject"].contains(where: name.hasPrefix) else { return false }
    return !hasPlaceholder(value) && !performanceCheckerVariables.contains(name)
  }

  /// Whether the value refers to a directory on the Mac. go-ios passes it on without replacing it.
  private static func hasPlaceholder(_ value: String) -> Bool {
    ["__TESTROOT__", "__TESTHOST__", "__TESTBUNDLE__", "__PLATFORMS__", "__DERIVEDDATA__"]
      .contains(where: value.contains)
  }

  /// Settings of `libRPAC.dylib`, which have no meaning without that library.
  private static let performanceCheckerVariables: Set = [
    "PERFC_ENABLE_EXTENDED_DIAGNOSTIC_FORMAT", "PERFC_ENABLE_PROFILE_MODE",
    "PERFC_RESET_INSERT_LIBRARIES", "PERFC_SUPPRESS_SYSTEM_REPORTS",
  ]

  /// Libraries that Xcode adds by itself. The last two only report problems and are on by default.
  /// Any other library, such as a sanitizer, changes how the tests run.
  private static let librariesOfXcode: Set = [
    "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib", "/usr/lib/libMainThreadChecker.dylib",
    "/usr/lib/libRPAC.dylib",
  ]

  /// Whether Xcode adds this variable to every test by itself, and dropping it is harmless.
  private static func isSetByXcode(_ name: String, _ value: String) -> Bool {
    switch name {
    case "APP_DISTRIBUTOR_ID_OVERRIDE": value == "com.apple.AppStore"
    case "IDE_CHOSEN_LOGGING_METHOD": value == "1"
    case "OS_ACTIVITY_DT_MODE": value == "YES"
    case "SQLITE_ENABLE_THREAD_ASSERTIONS": value == "1"
    case "TERM": value == "dumb"
    case "XCInjectBundleInto": value == "unused"
    case "XCODE_SCHEME_NAME", "XCODE_TEST_PLAN_NAME": true
    case "DYLD_INSERT_LIBRARIES":
      value.split(separator: ":", omittingEmptySubsequences: false)
        .allSatisfy { librariesOfXcode.contains(String($0)) }
    default: performanceCheckerVariables.contains(name) && value == "1"
    }
  }

  /// Reads the name in `__TESTHOST__/PlugIns/Name.xctest`, the only place where go-ios looks.
  private static func testBundleName(_ value: PropertyListValue?) throws(Refusal) -> String {
    let prefix = "__TESTHOST__/PlugIns/"
    let suffix = ".xctest"
    // Bytes, not characters. go-ios does not treat different spellings of `é` as equal.
    guard let string = value?.string, string.utf8.starts(with: prefix.utf8) else {
      throw .invalidValue("TestBundlePath")
    }
    let file = String(decoding: string.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    guard file.utf8.suffix(suffix.utf8.count).elementsEqual(suffix.utf8) else {
      throw .invalidValue("TestBundlePath")
    }
    let name = String(decoding: file.utf8.dropLast(suffix.utf8.count), as: UTF8.self)
    guard !name.isEmpty, !file.utf8.contains(UInt8(ascii: "/")),
      (try? RelativePath(file)) != nil
    else { throw .invalidValue("TestBundlePath") }
    return name
  }

  /// Shortens a name that the client chose, so that it is safe in a message.
  private static func excerpt(_ name: String) -> String {
    // One `Character` can hold any number of combining marks.
    String(String.UnicodeScalarView(name.unicodeScalars.prefix(100))).escapingInvisibleCharacters
  }

  /// Resolves a path such as `__TESTROOT__/Debug-iphoneos/App.app`.
  private static func path(
    _ value: PropertyListValue?, _ name: String, from xctestrun: RelativePath
  ) throws(Refusal) -> RelativePath {
    let prefix = "__TESTROOT__/"
    guard let string = value?.string, string.utf8.starts(with: prefix.utf8) else {
      throw .invalidValue(name)
    }
    let rest = String(decoding: string.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    do {
      // Xcode replaces __TESTROOT__ with the directory of the .xctestrun file.
      return try xctestrun.parent?.appending(rest) ?? RelativePath(rest)
    } catch {
      throw .invalidValue(name)
    }
  }
}

/// Leaves out the arguments and variables, so that printing a value does not reveal a secret.
extension XCTestRunFile: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String {
    "\(testBundleName.escapingInvisibleCharacters) in \(testHost)"
  }
  public var debugDescription: String { description }
  public var customMirror: Mirror {
    Mirror(self, children: ["description": description])
  }
}
