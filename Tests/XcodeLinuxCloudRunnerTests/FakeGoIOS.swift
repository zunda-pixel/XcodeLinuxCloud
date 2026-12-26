import Foundation
import Testing
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudRunner

/// A program that answers like go-ios 1.3.2 and keeps the state of an iPhone in files.
///
/// A test changes its behavior with a script that runs before a command.
final class FakeGoIOS: Sendable {
  static let udid = "00000000-0123456789ABCDEF"
  static let app = "com.example.App"
  static let runner = "com.example.AppUITests.xctrunner"

  let root = FileManager.default.temporaryDirectory.appending(path: "fake-\(UUID())")
  var executable: URL { root.appending(path: "ios") }

  init() throws {
    for name in ["state", "work", "run", "leases", "artifact"] {
      try FileManager.default.createDirectory(
        at: root.appending(path: name), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    }
    try write("installed", "com.example.Other Other\n")
    try write("running", "1 SpringBoard\n7 App\n")
    try write("tunnel", Self.tunnel("fd00::1"))
    try write("new-tunnel", Self.tunnel("fd00::1"))
    try write("devices", Self.udid)
    try write("result", GoIOSTestOutputTests.suites(GoIOSTestOutputTests.test("a", "passed")))
    try write("log", GoIOSTestOutputTests.log)
    try write("tests", GoIOSTestOutputTests.summary(1))
    try Self.script.replacing("STATE", with: root.appending(path: "state").path())
      .write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: executable.path())
    try waitUntilExecutable()
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  /// Another test that starts a program at the same moment gives it a copy of our open file for a
  /// short time. Until then, the system refuses to start the script.
  private func waitUntilExecutable() throws {
    for _ in 0..<100 {
      let process = Process()
      process.executableURL = executable
      process.environment = [:]
      do {
        try ChildProcess.start(process)
        while process.isRunning { usleep(1000) }
        try write("calls", "")
        return
      } catch { usleep(10_000) }
    }
    Issue.record("The script cannot be started")
  }

  static func tunnel(_ address: String) -> String {
    #"[{"address":"\#(address)","rsdPort":61337,"udid":"\#(udid)","userspaceTun":true}]"#
  }

  func write(_ name: String, _ text: String) throws {
    try text.write(to: root.appending(path: "state/\(name)"), atomically: true, encoding: .utf8)
  }

  func read(_ name: String) -> String {
    (try? String(contentsOf: root.appending(path: "state/\(name)"), encoding: .utf8)) ?? ""
  }

  /// Runs the script instead of the command, unless the script goes on.
  func before(_ command: String, _ script: String) throws { try write("before-\(command)", script) }

  /// The first word of every command so far.
  var calls: [String] {
    read("calls").split(separator: "\n").map { String($0.split(separator: " ")[0]) }
  }
  var installed: [String] { read("installed").split(separator: "\n").map(String.init) }

  func goIOS(maximumBytes: Int = 1 << 20) -> GoIOS {
    GoIOS(
      executable: executable, udid: Self.udid, directory: root.appending(path: "work"),
      maximumBytes: maximumBytes)
  }

  private static let script = #"""
    #!/bin/sh
    S='STATE'
    if [ $# = 0 ]; then exit; fi
    echo "$*" >> "$S/calls"
    env | sort > "$S/environment"
    fail() { echo "{\"level\":\"ERROR\",\"msg\":\"$1\",\"err\":\"for $GO_IOS_UDID\"}" >&2; exit 1; }
    if [ -f "$S/before-$1" ]; then . "$S/before-$1"; fi
    list() {
      separator='['
      while read -r first second; do printf "$separator$1" "$first" "$second" "$directory$first"; separator=','; done
      if [ "$separator" = '[' ]; then echo null; else echo ']'; fi
    }
    case $1 in
    list) echo "{\"deviceList\":[\"$(cat "$S/devices")\"]}" ;;
    info)
      echo '{"DeviceName":"text","ProductType":"iPhone16,1","ProductVersion":"18.5",' \
        '"PasswordProtected":false}' ;;
    image) echo '{"level":"INFO","msg":"image signature","signature":"00"}' >&2 ;;
    apps)
      # The two commands write the same place in two ways, like on an iPhone.
      list '{"CFBundleIdentifier":"%s","CFBundleName":"%s","Path":"/private/var/containers/%s"}' \
        < "$S/installed" ;;
    ps)
      separator='['
      while read -r id path; do
        printf "$separator"'{"Pid":%s,"Name":"%s","RealAppName":"%s"}' "$id" "${path##*/}" "$path"
        separator=','
      done < "$S/running"
      echo ']' ;;
    install)
      case $2 in
      */App.app) echo 'com.example.App App' >> "$S/installed" ;;
      */AppUITests-Runner.app)
        echo 'com.example.AppUITests.xctrunner AppUITests-Runner' >> "$S/installed" ;;
      *) fail 'no such app' ;;
      esac ;;
    uninstall)
      grep -v "^$2 " "$S/installed" > "$S/rest"
      mv "$S/rest" "$S/installed" ;;
    tunnel)
      if [ "$2" = ls ]; then cat "$S/tunnel" || fail 'no agent'; exit; fi
      trap 'rm "$S/tunnel"; exit 0' TERM
      cp "$S/new-tunnel" "$S/tunnel"
      while :; do sleep 0.05; done ;;
    runxctest | runtest)
      for argument; do case $argument in --log-output=*) log=${argument#*=} ;; esac; done
      cat "$S/tests" > "$log"
      cat "$S/result"
      cat "$S/log" >&2 ;;
    esac
    """#
}

/// An app with a UI test.
struct SampleArtifact {
  let url: URL
  let manifest: ArtifactManifest

  /// - Parameters:
  ///   - unitTests: What the program of a bundle with unit tests contains. `nil` makes a bundle with UI
  ///     tests.
  ///   - extra: More settings for the unit tests.
  init(
    in root: URL, names: (app: String, runner: String) = ("App", "AppUITests-Runner"),
    unitTests: Data? = nil, settings extra: [String: Any] = [:]
  ) throws {
    url = root.appending(path: "artifact")
    let app = "Debug-iphoneos/App.app"
    let runner = "Debug-iphoneos/AppUITests-Runner.app"
    let uiTest: [String: Any] = [
      "IsUITestBundle": true, "TestHostBundleIdentifier": FakeGoIOS.runner,
      "TestHostPath": "__TESTROOT__/\(runner)",
      "TestBundlePath": "__TESTHOST__/PlugIns/AppUITests.xctest",
      "UITargetAppPath": "__TESTROOT__/\(app)",
    ]
    let unitTest: [String: Any] = [
      "TestHostBundleIdentifier": FakeGoIOS.app, "TestHostPath": "__TESTROOT__/\(app)",
      "TestBundlePath": "__TESTHOST__/PlugIns/AppTests.xctest", "TestInteropMode": "complete",
    ].merging(extra) { $1 }
    let settings: [String: Any] = [
      "__xctestrun_metadata__": ["FormatVersion": 1],
      "Tests": unitTests == nil ? uiTest : unitTest,
    ]
    var contents: [String: Any] = [
      "App.xctestrun": settings,
      "\(app)/Info.plist": [
        "MinimumOSVersion": "18.0", "CFBundleIdentifier": FakeGoIOS.app, "CFBundleName": names.app,
        "CFBundleExecutable": "App",
      ],
      "\(runner)/Info.plist": [
        "MinimumOSVersion": "18.0", "CFBundleIdentifier": FakeGoIOS.runner,
        "CFBundleName": names.runner,
        "CFBundleExecutable": "AppUITests-Runner",
      ],
      "\(runner)/PlugIns/AppUITests.xctest/Info.plist": [String: Any](),
    ]
    if unitTests != nil {
      contents = contents.filter { !$0.key.hasPrefix(runner) }
      contents["\(app)/PlugIns/AppTests.xctest/Info.plist"] = [String: Any]()
    }
    var files: [ArtifactManifest.File] = []
    for (path, content) in contents.sorted(by: { $0.key < $1.key }) {
      let data = try PropertyListSerialization.data(
        fromPropertyList: content, format: .xml, options: 0)
      let file = url.appending(path: path)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: file)
      files.append(
        .init(
          path: try RelativePath(path), size: Int64(data.count), sha256: ContentDigest(of: data),
          isExecutable: false))
    }
    try unitTests?.write(to: url.appending(path: "\(app)/PlugIns/AppTests.xctest/AppTests"))
    var bundles = [
      ArtifactManifest.Bundle(
        path: try RelativePath(app), bundleIdentifier: BundleIdentifier(FakeGoIOS.app)!)
    ]
    if unitTests == nil {
      bundles.append(
        .init(
          path: try RelativePath(runner), bundleIdentifier: BundleIdentifier(FakeGoIOS.runner)!))
    }
    manifest = try ArtifactManifest(
      kind: .iOSDeviceTests, files: files, xctestrun: RelativePath("App.xctestrun"),
      bundles: bundles, xcodeVersion: "27.0", sdkVersion: "27.0",
      minimumIOSVersion: Version("18.0")!,
      limits: .standard)
  }
}
