import Foundation

/// An identifier that this system creates at random, so it reveals nothing about what it names.
public struct RandomID<Subject>: Hashable, Sendable, Codable, CustomStringConvertible {
  public let uuid: UUID

  public init(_ uuid: UUID = UUID()) {
    self.uuid = uuid
  }

  public init(from decoder: any Decoder) throws {
    uuid = try decoder.singleValueContainer().decode(UUID.self)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    // The same spelling as in a text, so that a script can compare them.
    try container.encode(description)
  }

  public var description: String { uuid.uuidString.lowercased() }
}

public typealias JobID = RandomID<Job>
public typealias RunnerID = RandomID<RunnerCapabilities>

/// Names a device without its UDID, which stays on the runner.
public typealias DeviceID = RandomID<DeviceCapabilities>
