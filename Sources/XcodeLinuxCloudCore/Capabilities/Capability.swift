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
  public var isAvailable: Bool
  public var values: [CapabilityKey: CapabilityValue]

  public init(isAvailable: Bool, values: [CapabilityKey: CapabilityValue]) {
    self.isAvailable = isAvailable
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

/// What a job needs from a runner and, if it uses a device, from that one device.
public struct JobRequirements: Hashable, Sendable, Codable {
  public var host: [CapabilityKey: CapabilityRequirement]
  /// `nil` if the job needs no device. An empty dictionary accepts any available device.
  public var device: [CapabilityKey: CapabilityRequirement]?

  public init(
    host: [CapabilityKey: CapabilityRequirement],
    device: [CapabilityKey: CapabilityRequirement]?
  ) {
    self.host = host
    self.device = device
  }

  public enum Match: Hashable, Sendable {
    case host
    case device(DeviceID)
  }

  /// Returns where the job can run, or `nil` if the runner cannot take it now.
  public func match(_ runner: RunnerCapabilities) -> Match? {
    guard Self.isSatisfied(host, by: runner.host) else { return nil }
    guard let device else { return .host }
    let candidate = runner.devices.first { candidate in
      candidate.capabilities.isAvailable
        && Self.isSatisfied(device, by: candidate.capabilities.values)
    }
    return candidate.map { .device($0.id) }
  }

  private static func isSatisfied(
    _ requirements: [CapabilityKey: CapabilityRequirement],
    by values: [CapabilityKey: CapabilityValue]
  ) -> Bool {
    requirements.allSatisfy { key, requirement in requirement.isSatisfied(by: values[key]) }
  }
}
