import Foundation
import Testing

@testable import XcodeLinuxCloudRunner

struct DeviceSetupTests {
  let fake: FakeGoIOS
  var setup: DeviceSetup { DeviceSetup(fake.goIOS()) }

  init() throws {
    fake = try FakeGoIOS()
    try fake.write("image", "")
  }

  /// `image list` depends on a file, and `mount` creates it.
  private func imageCanBeMounted(_ mount: String = #"echo mounted > "$S/image""#) throws {
    try fake.before(
      "image",
      """
      if [ "$2" = mount ]; then \(mount); exit; fi
      [ -s "$S/image" ] || exit 0
      """)
  }

  private func directory(_ name: String) throws -> URL {
    let url = fake.root.appending(path: name)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func image() throws -> URL {
    let url = try directory("Restore")
    try Data().write(to: url.appending(path: "BuildManifest.plist"))
    return url
  }

  @Test func `State comes from the iPhone`() async throws {
    try imageCanBeMounted()
    let state = try await setup.state()
    #expect(state.model == "iPhone16,1")
    #expect(!state.isLocked)
    #expect(state.developerImage == .missing)
    try fake.write("image", "mounted")
    #expect(try await setup.state().developerImage == .mounted)
  }

  @Test func `A problem with the image does not look like a missing pairing`() async throws {
    try fake.before("image", #"fail "device locked""#)
    let state = try await setup.state()
    #expect(state.version == "18.5")
    #expect(state.developerImage == .unknown("go-ios image failed: device locked: for <iPhone>"))
  }

  @Test func `Pairing waits until the iPhone answers`() async throws {
    try fake.before("info", #"[ -f "$S/paired" ] || fail "no pair record""#)
    try fake.before(
      "pair", #"if [ -f "$S/asked" ]; then : > "$S/paired"; else : > "$S/asked"; fi; exit 0"#)
    await #expect(throws: GoIOS.Problem.self) { try await setup.state() }
    try await setup.pair(pause: .milliseconds(1))
    #expect(fake.calls.count { $0 == "pair" } == 2)
  }

  @Test func `Pairing fails if nobody accepts, although go-ios reports success`() async throws {
    try fake.before("info", #"fail "no pair record""#)
    await #expect(throws: GoIOS.Problem.failed("go-ios info failed: no pair record: for <iPhone>"))
    {
      try await setup.pair(within: .milliseconds(1), pause: .milliseconds(1))
    }
  }

  @Test func `The reason of a refused pairing is shown`() async throws {
    try fake.before("info", #"fail "no pair record""#)
    try fake.before("pair", #"fail "user denied""#)
    await #expect(throws: GoIOS.Problem.failed("go-ios pair failed: user denied: for <iPhone>")) {
      try await setup.pair(within: .milliseconds(1), pause: .milliseconds(1))
    }
  }

  @Test(arguments: ["", "not a certificate", "-----BEGIN CERTIFICATE-----\nAAAA\n"])
  func `Another certificate is refused before go-ios starts`(_ text: String) async throws {
    let certificate = fake.root.appending(path: "root.cer")
    try Data(text.utf8).write(to: certificate)
    let (image, trust) = (try image(), try directory("trust"))
    await #expect(throws: DeviceSetup.Problem.notARootCertificate) {
      try await setup.mount(image, certificate: certificate, directory: trust)
    }
    #expect(fake.calls.isEmpty)
  }

  @Test func `A directory without a manifest is no image`() async throws {
    let (image, trust) = (try directory("empty"), try directory("trust"))
    await #expect(throws: DeviceSetup.Problem.notAnImage) {
      try await setup.mount(image, certificate: image, directory: trust)
    }
  }

  @Test func `go-ios trusts only the given certificate while it mounts`() async throws {
    try imageCanBeMounted(#"env > "$S/mount-environment"; echo mounted > "$S/image""#)
    let trust = GoIOS.Trust(
      file: URL(filePath: "/trust/root.pem"), emptyDirectory: URL(filePath: "/trust/empty"))
    try await fake.goIOS().mountImage(try image(), trust: trust, timeout: .seconds(20))
    let environment = fake.read("mount-environment").split(separator: "\n")
    #expect(environment.contains("SSL_CERT_FILE=/trust/root.pem"))
    #expect(environment.contains { $0.hasPrefix("SSL_CERT_DIR=/trust/empty") })
    #expect(try await fake.goIOS().hasDeveloperImage(timeout: .seconds(20)))
    #expect(!fake.read("environment").contains("SSL_CERT"))
  }
}
