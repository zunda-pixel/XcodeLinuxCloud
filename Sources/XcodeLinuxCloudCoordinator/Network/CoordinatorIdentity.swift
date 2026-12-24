import Crypto
import Foundation
import X509

/// The certificate by which clients recognize the coordinator, and its key (ADR-0007).
public struct CoordinatorIdentity: Sendable {
  /// Clients verify this name, whatever the address of the PC is.
  public static let hostName = "xlc-coordinator.internal"

  private static let fileName = "identity.json"
  private static let formatVersion = 1
  /// The most that Apple's systems accept.
  private static let validity: TimeInterval = 825 * 24 * 60 * 60

  /// The certificate as PEM. Clients pin it.
  public let certificate: String
  let privateKey: String
  public let expiresAt: Date

  private struct Content: Codable {
    let formatVersion: Int
    let certificate: String
    let privateKey: String
  }

  public enum Failure: Error, Hashable, Sendable {
    /// Creating another identity would lock out every paired client.
    case alreadyExists
    /// The coordinator has not been set up yet.
    case missing
    case damaged(String)
  }

  /// Creates a certificate and stores it. This is a step of the installation, never of the start.
  public static func create(in directory: URL) throws -> CoordinatorIdentity {
    try create(in: directory, now: Date())
  }

  static func create(in directory: URL, now: Date) throws -> CoordinatorIdentity {
    let directory = try StorageDirectory(directory)
    guard try !directory.names().contains(fileName) else { throw Failure.alreadyExists }
    let key = P256.Signing.PrivateKey()
    let name = try DistinguishedName { CommonName("XcodeLinuxCloud coordinator") }
    // The clock of a client may be a little behind.
    let start = now.addingTimeInterval(-60 * 60)
    let certificate = try Certificate(
      version: .v3, serialNumber: Certificate.SerialNumber(), publicKey: .init(key.publicKey),
      notValidBefore: start, notValidAfter: start.addingTimeInterval(validity - 1),
      issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
      extensions: Certificate.Extensions {
        Critical(BasicConstraints.notCertificateAuthority)
        // No key usage. Without the permission to sign certificates, BoringSSL would not accept that
        // this one signed itself, and that permission contradicts the line above.
        try ExtendedKeyUsage([.serverAuth])
        SubjectAlternativeNames([.dnsName(hostName)])
      },
      issuerPrivateKey: .init(key))
    let content = Content(
      formatVersion: formatVersion, certificate: try certificate.serializeAsPEM().pemString,
      privateKey: key.pemRepresentation)
    // One file, so that a crash cannot leave a certificate without its key.
    try directory.write(JSONEncoder().encode(content), to: fileName, at: now)
    return try CoordinatorIdentity(content)
  }

  public static func load(from directory: URL) throws -> CoordinatorIdentity {
    let directory = try StorageDirectory(directory)
    guard try directory.names().contains(fileName) else { throw Failure.missing }
    let data = try directory.read(fileName)
    // The errors of the decoder could quote the content, which includes the key.
    guard let content = try? JSONDecoder().decode(Content.self, from: data),
      content.formatVersion == formatVersion
    else { throw Failure.damaged("The file has an unknown format") }
    return try CoordinatorIdentity(content)
  }

  private init(_ content: Content) throws {
    guard let parsed = try? Certificate(pemEncoded: content.certificate),
      let key = try? P256.Signing.PrivateKey(pemRepresentation: content.privateKey)
    else { throw Failure.damaged("The certificate or the key cannot be read") }
    guard parsed.publicKey == .init(key.publicKey) else {
      throw Failure.damaged("The key does not belong to the certificate")
    }
    certificate = content.certificate
    privateKey = content.privateKey
    expiresAt = parsed.notValidAfter
  }

  /// Whether the owner should replace the certificate and pair the clients again.
  public func expiresSoon(now: Date = Date()) -> Bool {
    expiresAt < now.addingTimeInterval(60 * 24 * 60 * 60)
  }
}

extension CoordinatorIdentity: CustomStringConvertible, CustomReflectable {
  public var description: String { "CoordinatorIdentity(expiresAt: \(expiresAt))" }
  public var customMirror: Mirror { Mirror(self, children: ["expiresAt": expiresAt]) }
}
