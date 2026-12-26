import Foundation
import Testing

@testable import XcodeLinuxCloudCore

/// The settings imitate the sample files in go-ios. ``currentXcode(_:)`` adds what Xcode 26.2 to 26.4
/// wrote into files for devices that are public on GitHub, and what public files from Xcode 27 add.
@Suite("Settings in an .xctestrun file")
struct XCTestRunFileTests {
  static let unitTest: [String: any Sendable] = [
    "BlueprintName": "AppTests",
    "CommandLineArguments": [String](),
    "DefaultTestExecutionTimeAllowance": 600,
    "DependentProductPaths": ["__TESTROOT__/Debug-iphoneos/App.app"],
    "EnvironmentVariables": [
      "APP_DISTRIBUTOR_ID_OVERRIDE": "com.apple.AppStore", "OS_ACTIVITY_DT_MODE": "YES",
      "SQLITE_ENABLE_THREAD_ASSERTIONS": "1", "TERM": "dumb",
    ],
    "IsAppHostedTestBundle": true,
    "ParallelizationEnabled": true,
    "ProductModuleName": "AppTests",
    "SkipTestIdentifiers": ["SlowTests"],
    "SystemAttachmentLifetime": "deleteOnSuccess",
    "TestBundlePath": "__TESTHOST__/PlugIns/AppTests.xctest",
    "TestHostBundleIdentifier": "com.example.App",
    "TestHostPath": "__TESTROOT__/Debug-iphoneos/App.app",
    "TestLanguage": "",
    "TestRegion": "",
    "TestTimeoutsEnabled": false,
    "TestingEnvironmentVariables": [
      "DYLD_INSERT_LIBRARIES": "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib",
      "XCInjectBundleInto": "unused",
    ],
    "ToolchainsSettingValue": [String](),
  ]

  static let uiTest = unitTest.merging(
    [
      "BlueprintName": "AppUITests",
      "IsUITestBundle": true,
      "IsXCTRunnerHostedTestBundle": true,
      "TestHostBundleIdentifier": "com.example.AppUITests.xctrunner",
      "TestHostPath": "__TESTROOT__/Debug-iphoneos/AppUITests-Runner.app",
      "UITargetAppCommandLineArguments": [String](),
      "ProductModuleName": "AppUITests",
      "TestBundlePath": "__TESTHOST__/PlugIns/AppUITests.xctest",
      "TestingEnvironmentVariables": [String: String](),
      "UITargetAppEnvironmentVariables": [
        "APP_DISTRIBUTOR_ID_OVERRIDE": "com.apple.AppStore"
      ],
      "UITargetAppPath": "__TESTROOT__/Debug-iphoneos/App.app",
    ] as [String: any Sendable]
  ) { $1 }

  func version2(_ targets: [[String: any Sendable]]) -> [String: any Sendable] {
    [
      "__xctestrun_metadata__": ["FormatVersion": 2],
      "ContainerInfo": ["ContainerName": "App"],
      "TestPlan": ["Name": "App", "IsDefault": true] as [String: any Sendable],
      "TestConfigurations": [
        ["Name": "Default", "TestTargets": targets] as [String: any Sendable]
      ],
    ]
  }

  func read(
    _ content: [String: any Sendable], fixture: ArtifactFixture = ArtifactFixture(),
    format: PropertyListSerialization.PropertyListFormat = .xml
  ) throws -> XCTestRunFile {
    let data = try PropertyListSerialization.data(
      fromPropertyList: content, format: format, options: 0)
    return try XCTestRunFile(data, in: fixture.manifest())
  }

  func expectRefusal(
    _ refusal: XCTestRunFile.Refusal, _ changes: [String: any Sendable],
    base: [String: any Sendable] = unitTest, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(throws: refusal, sourceLocation: sourceLocation) {
      try read(version2([base.merging(changes) { $1 }]))
    }
  }

  @Test("What Xcode writes for a unit test is accepted in both formats")
  func unitTest() throws {
    let version1: [String: any Sendable] = [
      "__xctestrun_metadata__": ["FormatVersion": 1], "AppTests": Self.unitTest,
    ]
    for file in [
      try read(version2([Self.unitTest])), try read(version1),
      try read(version2([Self.unitTest]), format: .binary),
    ] {
      #expect(file.targetName == "AppTests")
      #expect(!file.isUITest)
      #expect(file.testHost.string == "com.example.App")
      #expect(file.uiTargetAppPath == nil)
    }
  }

  @Test("A UI test names its runner and the app that it controls")
  func uiTest() throws {
    let file = try read(version2([Self.uiTest]))
    #expect(file.isUITest)
    #expect(file.testHostPath.string == "Debug-iphoneos/AppUITests-Runner.app")
    #expect(file.uiTargetAppPath?.string == "Debug-iphoneos/App.app")
  }

  /// Adds the settings that a current Xcode writes for a new project.
  static func currentXcode(_ target: [String: any Sendable]) -> [String: any Sendable] {
    let isUITest = target["IsUITestBundle"] != nil
    let checker = [
      "DYLD_INSERT_LIBRARIES": "/usr/lib/libRPAC.dylib",
      "PERFC_ENABLE_EXTENDED_DIAGNOSTIC_FORMAT": "1", "PERFC_ENABLE_PROFILE_MODE": "1",
      "PERFC_RESET_INSERT_LIBRARIES": "1", "PERFC_SUPPRESS_SYSTEM_REPORTS": "1",
    ]
    let names = ["XCODE_SCHEME_NAME": "App", "XCODE_TEST_PLAN_NAME": "App"]
    var testing = names.merging(["PERFC_SUPPRESS_SYSTEM_REPORTS": "1"]) { $1 }
    let inject = "__TESTHOST__/Frameworks/libXCTestBundleInject.dylib:"
    testing["DYLD_INSERT_LIBRARIES"] = (isUITest ? "" : inject) + "/usr/lib/libRPAC.dylib"
    if !isUITest { testing["XCInjectBundleInto"] = "unused" }
    var result = target
    result["EnvironmentVariables"] = [
      "APP_DISTRIBUTOR_ID_OVERRIDE": "com.apple.AppStore", "IDE_CHOSEN_LOGGING_METHOD": "1",
      "OS_ACTIVITY_DT_MODE": "YES", "SQLITE_ENABLE_THREAD_ASSERTIONS": "1", "TERM": "dumb",
    ].merging(checker) { $1 }
    result["TestingEnvironmentVariables"] = testing
    result["IsMemoryTaggingAddressSanitizerEnabled"] = false
    result["TestInteropMode"] = "complete"
    result["RunOrder"] = isUITest ? 1 : 0
    if !isUITest { result["InProcessParallelizationEnabled"] = false }
    result["ProcessNamesForCrashReportCollection"] = ["App"]
    if isUITest {
      result["UITargetAppEnvironmentVariables"] = names.merging(
        ["APP_DISTRIBUTOR_ID_OVERRIDE": "com.apple.AppStore"]) { $1 }
      result["UITargetAppPerformanceAntipatternCheckerEnabled"] = true
    }
    return result
  }

  @Test("What Xcode 26 and 27 write is accepted, without the diagnostics for go-ios")
  func currentXcode() throws {
    let unitTest = try read(version2([Self.currentXcode(Self.unitTest)]))
    #expect(unitTest.environment.isEmpty)
    let uiTest = try read(version2([Self.currentXcode(Self.uiTest)]))
    // go-ios would let its own libraries be replaced.
    #expect(
      Set(uiTest.environment.keys) == [
        "APP_DISTRIBUTOR_ID_OVERRIDE", "IDE_CHOSEN_LOGGING_METHOD", "OS_ACTIVITY_DT_MODE",
        "SQLITE_ENABLE_THREAD_ASSERTIONS", "TERM", "XCODE_SCHEME_NAME", "XCODE_TEST_PLAN_NAME",
      ])
    for change in [
      ["IsMemoryTaggingAddressSanitizerEnabled": true], ["UseUITargetAppProvidedByTests": true],
      ["InProcessParallelizationEnabled": true],
    ] { expectRefusal(.unsupportedSetting(change.keys.first!), change, base: Self.uiTest) }
    #expect(throws: Never.self) {
      try read(version2([Self.unitTest.merging(["TestInteropMode": "limited"]) { $1 }]))
    }
    for mode in ["none", "strict", ""] {
      expectRefusal(.unsupportedSetting("TestInteropMode"), ["TestInteropMode": mode])
    }
    // A sanitizer next to Xcode's own library.
    for base in [Self.unitTest, Self.uiTest] {
      expectRefusal(
        .unsupportedSetting("EnvironmentVariables.DYLD_INSERT_LIBRARIES"),
        [
          "EnvironmentVariables": [
            "DYLD_INSERT_LIBRARIES": "/usr/lib/libRPAC.dylib:libclang_rt.asan_ios.dylib"
          ]
        ], base: base)
    }
  }

  @Test("Only the targets of enabled configurations count")
  func disabledConfiguration() throws {
    func file(_ configurations: [(isEnabled: any Sendable, target: [String: any Sendable])]) throws
      -> XCTestRunFile
    {
      var root = version2([])
      root["TestConfigurations"] = configurations.map {
        ["Name": "A", "IsEnabled": $0.isEnabled, "TestTargets": [$0.target]]
          as [String: any Sendable]
      }
      return try read(root)
    }
    #expect(try !file([(true, Self.unitTest), (false, Self.uiTest)]).isUITest)
    #expect(throws: XCTestRunFile.Refusal.notExactlyOneTarget(0)) {
      try file([(false, Self.unitTest)])
    }
    #expect(throws: XCTestRunFile.Refusal.invalidValue("IsEnabled")) {
      try file([("NO", Self.unitTest)])
    }
  }

  @Test("Paths are relative to the directory of the .xctestrun file")
  func subdirectory() throws {
    var fixture = ArtifactFixture()
    fixture.files = fixture.files.map { "Products/\($0)" }
    fixture.bundles = fixture.bundles.map { ("Products/\($0.0)", $0.1) }
    fixture.xctestrun = "Products/Tests.xctestrun"
    let file = try read(version2([Self.unitTest]), fixture: fixture)
    #expect(file.testHostPath.string == "Products/Debug-iphoneos/App.app")
  }

  @Test("A file with no target or several targets is refused")
  func targetCount() {
    for targets in [[], [Self.unitTest, Self.uiTest]] {
      #expect(throws: XCTestRunFile.Refusal.notExactlyOneTarget(targets.count)) {
        try read(version2(targets))
      }
    }
    #expect(throws: XCTestRunFile.Refusal.notExactlyOneTarget(2)) {
      try read([
        "__xctestrun_metadata__": ["FormatVersion": 1], "A": Self.unitTest, "B": Self.uiTest,
      ])
    }
  }

  @Test("Settings that go-ios would silently drop are refused")
  func droppedSettings() {
    expectRefusal(
      .unsupportedSetting("EnvironmentVariables.SERVER"),
      ["EnvironmentVariables": ["SERVER": "test"]])
    expectRefusal(
      .unsupportedSetting("TestingEnvironmentVariables.DYLD_INSERT_LIBRARIES"),
      ["TestingEnvironmentVariables": ["DYLD_INSERT_LIBRARIES": "libclang_rt.asan_ios.dylib"]])
    expectRefusal(.unsupportedSetting("TestLanguage"), ["TestLanguage": "ja"])
    expectRefusal(.unsupportedSetting("TestRegion"), ["TestRegion": "JP"])
    expectRefusal(.unsupportedSetting("TestTimeoutsEnabled"), ["TestTimeoutsEnabled": true])
    expectRefusal(.unsupportedSetting("RunOrder"), ["RunOrder": "random"])
    expectRefusal(
      .unsupportedSetting("UITargetAppCommandLineArguments"),
      ["UITargetAppCommandLineArguments": ["-reset"]], base: Self.uiTest)
    // go-ios would give this to the test runner instead of the app.
    expectRefusal(
      .unsupportedSetting("UITargetAppEnvironmentVariables.SERVER"),
      ["UITargetAppEnvironmentVariables": ["SERVER": "test"]], base: Self.uiTest)
    expectRefusal(
      .unsupportedSetting("CommandLineArguments"),
      ["CommandLineArguments": ["-data", "__TESTROOT__/data"]])
  }

  /// Both work on an iPhone (issue #5).
  @Test("A module name can differ from the bundle name")
  func moduleName() throws {
    let names = [
      "ProductModuleName": "App_Tests", "TestBundlePath": "__TESTHOST__/PlugIns/App-Tests.xctest",
    ]
    #expect(throws: Never.self) { try read(version2([Self.unitTest.merging(names) { $1 }])) }
    var fixture = ArtifactFixture()
    fixture.files.append("Debug-iphoneos/AppUITests-Runner.app/PlugIns/App-Tests.xctest/Info.plist")
    #expect(throws: Never.self) {
      try read(version2([Self.uiTest.merging(names) { $1 }]), fixture: fixture)
    }
  }

  @Test("A single test cannot be skipped, because it would run anyway")
  func skippedTest() {
    for name in ["Tests/testA", "Tests/testA()"] {
      expectRefusal(
        .unsupportedSetting("SkipTestIdentifiers"), ["SkipTestIdentifiers": ["Other", name]])
    }
  }

  @Test(
    "Variables that would break the runner of a UI test are refused",
    arguments: [
      ("DYLD_INSERT_LIBRARIES", "libclang_rt.asan_ios.dylib"), ("XCTestSessionIdentifier", "x"),
      ("DATA", "__TESTROOT__/data"),
    ])
  func reservedVariables(name: String, value: String) {
    expectRefusal(
      .unsupportedSetting("EnvironmentVariables.\(name)"),
      ["EnvironmentVariables": [name: value]], base: Self.uiTest)
  }

  @Test("The runner of a UI test may get variables, because go-ios passes them on")
  func uiTestEnvironment() throws {
    let target = Self.uiTest.merging(["EnvironmentVariables": ["SERVER": "test"]]) { $1 }
    #expect(throws: Never.self) { try read(version2([target])) }
  }

  @Test("Unknown settings are refused at every level")
  func unknownSettings() {
    expectRefusal(.unknownSetting("NewInXcode"), ["NewInXcode": true])
    var root = version2([Self.unitTest])
    root["NewAtTop"] = true
    #expect(throws: XCTestRunFile.Refusal.unknownSetting("NewAtTop")) { try read(root) }
    root["NewAtTop"] = nil
    root["TestConfigurations"] = [
      ["Name": "A", "TestTargets": [Self.unitTest], "NewInside": 1] as [String: any Sendable]
    ]
    #expect(throws: XCTestRunFile.Refusal.unknownSetting("NewInside")) { try read(root) }
  }

  @Test("An app outside the artifact is refused")
  func foreignApp() {
    expectRefusal(
      .notInArtifact("TestHostBundleIdentifier"),
      ["TestHostBundleIdentifier": "com.apple.mobilemail"])
    expectRefusal(
      .notInArtifact("TestHostBundleIdentifier"),
      ["TestHostPath": "__TESTROOT__/Debug-iphoneos/AppUITests-Runner.app"])
    expectRefusal(
      .notInArtifact("UITargetAppPath"),
      ["UITargetAppPath": "__TESTROOT__/Debug-iphoneos/Mail.app"], base: Self.uiTest)
  }

  @Test("A path outside the artifact is refused")
  func foreignPath() {
    for path in ["/Applications/App.app", "__TESTROOT__/../App.app", "__TESTROOT__App.app"] {
      expectRefusal(.invalidValue("TestHostPath"), ["TestHostPath": path])
    }
  }

  @Test(
    "A test bundle is accepted only where go-ios looks for it",
    arguments: [
      "__TESTROOT__/Elsewhere/AppTests.xctest", "__TESTHOST__/PlugIns/AppTests.bundle",
      "__TESTHOST__/PlugIns/a/AppTests.xctest", "__TESTHOST__/PlugIns/.xctest", "AppTests.xctest",
    ])
  func testBundlePath(path: String) {
    expectRefusal(.invalidValue("TestBundlePath"), ["TestBundlePath": path])
  }

  @Test("A test bundle that the artifact does not contain is refused")
  func missingTestBundle() {
    expectRefusal(
      .notInArtifact("TestBundlePath"),
      ["TestBundlePath": "__TESTHOST__/PlugIns/OtherTests.xctest"])
  }

  @Test("Swift Testing works only in unit tests without a selection and arguments")
  func swiftTesting() throws {
    var target = Self.unitTest
    target["SkipTestIdentifiers"] = nil
    let file = try read(version2([target]))
    try file.checkForSwiftTesting()
    #expect(file.interopMode == "limited")
    target["TestInteropMode"] = "complete"
    #expect(try read(version2([target])).interopMode == "complete")

    let settings: [(String, any Sendable, XCTestRunFile.SwiftTestingLimit)] = [
      ("OnlyTestIdentifiers", ["A"], .selection), ("SkipTestIdentifiers", ["A"], .selection),
      ("CommandLineArguments", ["-a"], .arguments),
    ]
    for (name, value, limit) in settings {
      var changed = target
      changed[name] = value
      #expect(throws: XCTestRunFile.Refusal.swiftTesting(limit)) {
        try read(version2([changed])).checkForSwiftTesting()
      }
    }
    #expect(throws: XCTestRunFile.Refusal.swiftTesting(.uiTests)) {
      try read(version2([Self.uiTest])).checkForSwiftTesting()
    }
  }

  @Test("go-ios gets a new file that says the same and nothing more")
  func contentForGoIOS() throws {
    var target = Self.uiTest
    target["OnlyTestIdentifiers"] = ["A/testB"]
    target["CommandLineArguments"] = ["-x"]
    target["EnvironmentVariables"] = ["SERVER": "a", "KEEP": "1"]
    target["TestingEnvironmentVariables"] = ["SERVER": "b"]
    let content = try read(version2([target])).contentForGoIOS(uiTargetAppName: "My App")
    let value = try PropertyListValue(untrusted: content)
    #expect(
      value
        == .dictionary([
          "__xctestrun_metadata__": .dictionary(["FormatVersion": .integer(2)]),
          "TestConfigurations": .array([
            .dictionary([
              "Name": .string("Default"),
              "TestTargets": .array([
                .dictionary([
                  "IsUITestBundle": .boolean(true),
                  "TestHostBundleIdentifier": .string("com.example.AppUITests.xctrunner"),
                  "TestBundlePath": .string("__TESTHOST__/PlugIns/AppUITests.xctest"),
                  "UITargetAppPath": .string("__TESTROOT__/My App.app"),
                  "OnlyTestIdentifiers": .array([.string("A/testB")]),
                  "SkipTestIdentifiers": .array([.string("SlowTests")]),
                  "CommandLineArguments": .array([.string("-x")]),
                  "EnvironmentVariables": .dictionary([
                    "SERVER": .string("b"), "KEEP": .string("1"),
                  ]),
                ])
              ]),
            ])
          ]),
        ]))
  }

  @Test("Without a selection, go-ios is told to run every test")
  func noSelection() throws {
    var target = Self.unitTest
    target["SkipTestIdentifiers"] = nil
    let withoutKeys = target
    target["SkipTestIdentifiers"] = [String]()
    for target in [withoutKeys, target] {
      let content = try read(version2([target])).contentForGoIOS(uiTargetAppName: nil)
      let root = try #require(try PropertyListValue(untrusted: content).dictionary)
      let configuration = try #require(root["TestConfigurations"]?.array?.first?.dictionary)
      let written = try #require(configuration["TestTargets"]?.array?.first?.dictionary)
      #expect(written["OnlyTestIdentifiers"] == nil)
      #expect(written["SkipTestIdentifiers"] == nil)
    }
    expectRefusal(.invalidValue("OnlyTestIdentifiers"), ["OnlyTestIdentifiers": [String]()])
  }

  @Test("Control characters in an argument reach go-ios unchanged")
  func controlCharacters() throws {
    let target = Self.uiTest.merging(["CommandLineArguments": ["a\rb\u{1}"]]) { $1 }
    let file = try read(version2([target]), format: .binary)
    let copy = try PropertyListValue(untrusted: file.contentForGoIOS(uiTargetAppName: "App"))
    #expect(file.arguments == ["a\rb\u{1}"])
    #expect("\(copy)".contains(#"a\rb\u{01}"#))
  }

  @Test("An app name that go-ios cannot look up is refused", arguments: [nil, "", "a/b"])
  func unusableAppName(name: String?) throws {
    let file = try read(version2([Self.uiTest]))
    #expect(throws: XCTestRunFile.EncodingProblem.unusableAppName) {
      try file.contentForGoIOS(uiTargetAppName: name)
    }
    #expect(throws: Never.self) {
      try read(version2([Self.unitTest])).contentForGoIOS(uiTargetAppName: nil)
    }
  }

  @Test("A long or invisible name is shortened and escaped in the message")
  func excerpt() {
    expectRefusal(
      .unknownSetting(#"\u{202E}"# + String(repeating: "x", count: 99)),
      ["\u{202E}" + String(repeating: "x", count: 5_000): true])
    expectRefusal(
      .unknownSetting(
        "a" + String(repeating: "\u{301}", count: 6)
          + String(repeating: #"\u{301}"#, count: 24)),
      ["a" + String(repeating: "\u{301}", count: 30): true])
  }

  @Test("An invisible character in the name of the test bundle is visible when printed")
  func invisibleBundleName() throws {
    var fixture = ArtifactFixture()
    fixture.files.append("Debug-iphoneos/App.app/PlugIns/A\u{202E}B.xctest/Info.plist")
    let target = Self.unitTest.merging([
      "TestBundlePath": "__TESTHOST__/PlugIns/A\u{202E}B.xctest"
    ]) { $1 }
    let file = try read(version2([target]), fixture: fixture)
    #expect(file.description == #"A\u{202E}B in com.example.App"#)
  }

  @Test("Printing a file does not reveal its variables or arguments")
  func secrets() throws {
    let target = Self.uiTest.merging(
      [
        "CommandLineArguments": ["secret"], "EnvironmentVariables": ["TOKEN": "secret"],
      ] as [String: any Sendable]
    ) { $1 }
    let file = try read(version2([target]))
    #expect(file.environment == ["TOKEN": "secret"])
    var dumped = ""
    dump(file, to: &dumped)
    for text in ["\(file)", String(reflecting: file), String(reflecting: [file]), dumped] {
      #expect(!text.contains("secret"))
    }
  }

  @Test("Settings with an unexpected type are refused")
  func wrongTypes() {
    expectRefusal(.invalidValue("IsUITestBundle"), ["IsUITestBundle": "YES"])
    expectRefusal(.invalidValue("OnlyTestIdentifiers"), ["OnlyTestIdentifiers": "Tests"])
    expectRefusal(.invalidValue("EnvironmentVariables"), ["EnvironmentVariables": ["A": 1]])
    expectRefusal(
      .invalidValue("TestHostBundleIdentifier"), ["TestHostBundleIdentifier": "--udid=x"])
  }

  @Test("Other versions and broken files are refused")
  func brokenFiles() throws {
    #expect(throws: XCTestRunFile.Refusal.unsupportedFormatVersion(3)) {
      try read(["__xctestrun_metadata__": ["FormatVersion": 3]])
    }
    let manifest = try ArtifactFixture().manifest()
    let deep =
      "<plist version=\"1.0\">" + String(repeating: "<array>", count: 50_000)
      + String(repeating: "</array>", count: 50_000) + "</plist>"
    for data in [Data(), Data("no".utf8), Data("<plist><dict/></plist>".utf8), Data(deep.utf8)] {
      #expect(throws: XCTestRunFile.Refusal.malformed) { try XCTestRunFile(data, in: manifest) }
    }
  }
}
