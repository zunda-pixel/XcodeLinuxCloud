import Foundation
import XcodeLinuxCloudCore

/// Where the coordinator is and how to recognize it. This is not secret.
public struct PairedCoordinator: Hashable, Sendable {
  public let address: PrivateAddress
  public let port: Int
  /// The only certificate that this machine trusts, as PEM.
  public let certificate: String

  public init(address: PrivateAddress, port: Int, certificate: String) {
    self.address = address
    self.port = port
    self.certificate = certificate
  }

  public init(_ text: PairingText) {
    self.init(address: text.address, port: text.port, certificate: text.certificate)
  }
}

extension PairedCoordinator: Codable {
  private enum Key: CodingKey {
    case address, port, certificate
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    guard let address = PrivateAddress(try container.decode(String.self, forKey: .address)) else {
      throw DecodingError.dataCorruptedError(
        forKey: .address, in: container, debugDescription: "Not a private address")
    }
    let port = try container.decode(Int.self, forKey: .port)
    guard (1...65535).contains(port) else {
      throw DecodingError.dataCorruptedError(
        forKey: .port, in: container, debugDescription: "Not a port")
    }
    self.init(
      address: address, port: port,
      certificate: try container.decode(String.self, forKey: .certificate))
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Key.self)
    try container.encode(address.description, forKey: .address)
    try container.encode(port, forKey: .port)
    try container.encode(certificate, forKey: .certificate)
  }
}
