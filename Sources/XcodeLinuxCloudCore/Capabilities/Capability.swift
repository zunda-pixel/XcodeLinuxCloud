/// The name of a fact about a runner or a device, such as `tool.go-ios`.
public struct CapabilityKey: Hashable, Sendable, Codable, CodingKeyRepresentable,
  CustomStringConvertible
{
  public let name: String

  /// Fails unless the name consists of lowercase ASCII letters, digits, `-`, and single dots.
  public init?(_ name: String) {
    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
    let isValid = parts.allSatisfy { part in
      !part.isEmpty
        && part.utf8.allSatisfy { byte in
          (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x2D
        }
    }
    guard isValid, name.utf8.count <= 128 else { return nil }
    self.name = name
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard let key = CapabilityKey(try container.decode(String.self)) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Not a capability name")
    }
    self = key
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(name)
  }

  public init?(codingKey: some CodingKey) {
    self.init(codingKey.stringValue)
  }

  public var codingKey: any CodingKey { Name(stringValue: name) }

  public var description: String { name }

  /// Experimental capabilities serve only jobs that name them.
  public var isExperimental: Bool { name.hasPrefix("experimental.") }

  private struct Name: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }
}

/// A fact that the runner checked. A runner leaves out what it could not check.
public enum CapabilityValue: Hashable, Sendable, Codable {
  case text(String)
  case version(Version)
}

public enum CapabilityRequirement: Hashable, Sendable, Codable {
  case equals(CapabilityValue)
  case atLeast(Version)

  /// A missing value or a value of another type never satisfies a requirement.
  func isSatisfied(by value: CapabilityValue?) -> Bool {
    switch (self, value) {
    case (.equals(let expected), .some(let actual)): expected == actual
    case (.atLeast(let minimum), .version(let actual)): actual >= minimum
    case (.atLeast, .text), (_, nil): false
    }
  }
}

public struct DeviceCapabilities: Hashable, Sendable, Codable {
  public var availability: Availability
  public var values: [CapabilityKey: CapabilityValue]

  public enum Availability: Hashable, Sendable, Codable {
    case available
    /// A job holds the lease.
    case leased
    /// The device needs attention. The reason must not contain its UDID, serial number, or name.
    case unavailable(reason: String)
  }

  public init(availability: Availability, values: [CapabilityKey: CapabilityValue]) {
    self.availability = availability
    self.values = values
  }
}

public struct RunnerCapabilities: Hashable, Sendable, Codable {
  public var host: [CapabilityKey: CapabilityValue]
  public var devices: [Device]

  public struct Device: Hashable, Sendable, Codable, Identifiable {
    public let id: DeviceID
    public var capabilities: DeviceCapabilities

    public init(id: DeviceID, capabilities: DeviceCapabilities) {
      self.id = id
      self.capabilities = capabilities
    }
  }

  public init(host: [CapabilityKey: CapabilityValue], devices: [Device]) {
    self.host = host
    self.devices = devices
  }
}

extension [CapabilityKey: CapabilityRequirement] {
  func areSatisfied(by values: [CapabilityKey: CapabilityValue]) -> Bool {
    allSatisfy { key, requirement in requirement.isSatisfied(by: values[key]) }
  }
}
