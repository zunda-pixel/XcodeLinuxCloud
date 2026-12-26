import Foundation
import Testing
import XcodeLinuxCloudCore

@Suite("Capability matching")
struct CapabilityTests {
  let os = CapabilityKey("os")!
  let goIOS = CapabilityKey("tool.go-ios")!
  let iOS = CapabilityKey("ios.version")!
  let model = CapabilityKey("model")!
  let xtool = CapabilityKey("experimental.xtool")!

  func device(
    _ values: [CapabilityKey: CapabilityValue],
    availability: DeviceCapabilities.Availability = .available
  ) -> RunnerCapabilities.Device {
    .init(id: DeviceID(), capabilities: .init(availability: availability, values: values))
  }

  func version(_ string: String) -> CapabilityValue { .version(Version(string)!) }

  func request(
    host: [CapabilityKey: CapabilityRequirement] = [:],
    device: [CapabilityKey: CapabilityRequirement] = [:]
  ) -> JobRequest {
    JobRequest(
      work: .iOSDeviceTests(artifact: ContentDigest(of: Data()), deviceRequirements: device),
      hostRequirements: host)
  }

  @Test("A device job runs on the first available device that meets every requirement")
  func matchDevice() {
    let suitable: [CapabilityKey: CapabilityValue] = [
      iOS: version("18.2"), model: .text("iPhone16,1"),
    ]
    let wanted = device(suitable)
    let runner = RunnerCapabilities(
      host: [os: .text("linux"), goIOS: version("1.3.2")],
      devices: [
        device(suitable, availability: .leased),
        device(suitable, availability: .unavailable(reason: "Cleanup failed")),
        device([iOS: version("17.7"), model: .text("iPhone16,1")]),
        wanted,
      ])
    let request = request(
      host: [os: .equals(.text("linux")), goIOS: .atLeast(Version("1.3")!)],
      device: [iOS: .atLeast(Version("18")!), model: .equals(.text("iPhone16,1"))])
    #expect(request.placement(on: runner) == .device(wanted.id))
  }

  @Test("Requirements are not met by two devices together")
  func requirementsOnOneDevice() {
    let runner = RunnerCapabilities(
      host: [:],
      devices: [
        device([iOS: version("18.2"), model: .text("iPhone15,4")]),
        device([iOS: version("17.7"), model: .text("iPhone16,1")]),
      ])
    let request = request(
      device: [iOS: .atLeast(Version("18")!), model: .equals(.text("iPhone16,1"))])
    #expect(request.placement(on: runner) == nil)
  }

  @Test("A device job without requirements still needs a device")
  func noDevice() {
    let host = RunnerCapabilities(host: [:], devices: [])
    #expect(request().placement(on: host) == nil)
    let phone = device([:])
    #expect(
      request().placement(on: RunnerCapabilities(host: [:], devices: [phone]))
        == .device(phone.id))
  }

  @Test("A missing value or a value of another type does not match")
  func missingValue() {
    let runner = RunnerCapabilities(host: [goIOS: .text("1.3.2")], devices: [device([:])])
    for request in [
      request(host: [os: .equals(.text("linux"))]),
      request(host: [goIOS: .atLeast(Version("1")!)]),
      request(host: [goIOS: .equals(version("1.3.2"))]),
      request(device: [iOS: .atLeast(Version("18")!)]),
    ] {
      #expect(request.placement(on: runner) == nil)
    }
  }

  @Test("An experimental capability does not stand in for the regular one")
  func experimental() {
    let phone = device([:])
    let runner = RunnerCapabilities(host: [xtool: version("2.0")], devices: [phone])
    let regular = request(host: [CapabilityKey("xtool")!: .atLeast(Version("1")!)])
    let experimental = request(host: [xtool: .atLeast(Version("2")!)])
    #expect(xtool.isExperimental)
    #expect(regular.placement(on: runner) == nil)
    #expect(experimental.placement(on: runner) == .device(phone.id))
  }

  @Test(
    "Names outside the allowed form are rejected",
    arguments: [
      "", ".", "a.", ".a", "a..b", "A", "a b", "a/b", "é", String(repeating: "a", count: 129),
    ]
  )
  func invalidKeys(name: String) {
    #expect(CapabilityKey(name) == nil)
  }

  @Test("Capabilities survive being sent as JSON, with names as keys")
  func coding() throws {
    let runner = RunnerCapabilities(
      host: [os: .text("linux")], devices: [device([iOS: version("18.2")])])
    let data = try JSONEncoder().encode(runner)
    #expect(String(decoding: data, as: UTF8.self).contains(#""os":{"#))
    #expect(try JSONDecoder().decode(RunnerCapabilities.self, from: data) == runner)
  }
}

@Suite("Versions")
struct VersionTests {
  @Test("Versions compare by number, and trailing zeros do not matter")
  func order() throws {
    let versions = try ["17.4.1", "18", "18.0.1", "18.2", "18.10"].map {
      try #require(Version($0))
    }
    #expect(versions.shuffled().sorted() == versions)
    #expect(Version("18") == Version("18.0.0"))
    #expect(Set([Version("18"), Version("18.0")]).count == 1)
  }

  @Test(
    "Anything but dotted numbers is rejected",
    arguments: [
      "", ".", "18.", ".18", "18..1", "18b1", "+18", "-1", " 18", "1.2.3.4.5",
      "99999999999999999999", "１８",
    ])
  func invalid(string: String) {
    #expect(Version(string) == nil)
  }
}

@Suite("Test reports")
struct TestReportTests {
  func report(_ statuses: TestReport.Status...) -> TestReport {
    TestReport(
      cases: statuses.enumerated().map { index, status in
        .init(className: "Tests", methodName: "test\(index)", status: status, seconds: 0)
      })
  }

  @Test("Only a report in which every test is known to have passed is a pass")
  func outcomes() {
    #expect(report(.passed, .expectedFailure).outcomeOfCompleteRun == .passed)
    #expect(report(.passed, .failed).outcomeOfCompleteRun == .testsFailed)
    #expect(report(.stalled, .failed).outcomeOfCompleteRun == .testsFailed)
    #expect(report(.passed, .stalled).outcomeOfCompleteRun == .infrastructureError)
    #expect(report(.failed, .unknown("")).outcomeOfCompleteRun == .infrastructureError)
    #expect(report().outcomeOfCompleteRun == .infrastructureError)
    #expect(report(.passed, .skipped).outcomeOfCompleteRun == .passed)
    #expect(report(.skipped, .failed).outcomeOfCompleteRun == .testsFailed)
    #expect(report(.skipped, .skipped).outcomeOfCompleteRun == .infrastructureError)
    #expect(report(.passed, .crashed).outcomeOfCompleteRun == .testsFailed)
    var other = report(.passed)
    other.failuresOutsideTests = 1
    #expect(other.outcomeOfCompleteRun == .testsFailed)
    #expect(report(.crashed, .unknown("")).outcomeOfCompleteRun == .infrastructureError)
  }
}
