import Crypto
import Foundation
import X509
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// The certificate by which clients recognize the coordinator, and its key (ADR-0007).
public struct CoordinatorIdentity: Sendable {
  static let hostName = PairingText.hostName

  private static let fileName = "identity.json"
  private static let formatVersion = 1
  /// Apple's systems accept 825 days. This leaves a margin for different ways to count.
  private static let validity: TimeInterval = 820 * 24 * 60 * 60

  /// The certificate as PEM. Clients pin it.
  public let certificate: String
  let privateKey: String
  public let expiresAt: Date

  private struct Content: Codable {
    let formatVersion: Int
    let certificate: String
    let privateKey: String
  }

  public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
    /// Creating another identity would lock out every paired client.
    case alreadyExists
    /// The coordinator has not been set up yet.
    case missing
    case damaged(String)

    public var description: String {
      switch self {
      case .alreadyExists:
        "There is a certificate already. Another one would lock out every client."
      case .missing: "There is no certificate yet. Run the setup first."
      case .damaged(let reason): "The certificate is damaged. \(reason)."
      }
    }
  }

  /// Creates a certificate and stores it. This is a step of the installation, never of the start.
  public static func create(in directory: URL) throws -> CoordinatorIdentity {
    try create(in: directory, now: Date())
  }

  /// Replaces the certificate and its key, also if they are damaged. No client can connect afterwards
  /// until it has the new certificate.
  static func replace(in directory: URL) throws -> CoordinatorIdentity {
    let file = directory.appending(path: "identity/\(fileName)").path(percentEncoded: false)
    guard try FileDescriptor.exists(file) else { throw Failure.missing }
    return try create(in: directory, now: Date(), replacesOther: true)
  }

  static func create(
    in directory: URL, now: Date, hostName: String = hostName, replacesOther: Bool = false
  ) throws -> CoordinatorIdentity {
    // Two commands at once could otherwise both find nothing, and the second would replace the
    // identity of the first.
    // Opening a directory deletes the temporary files in it. They could belong to another command,
    // so the lock comes first. It is in the parent directory, which has no temporary files.
    let lock = try DirectoryLock(in: StorageDirectory(directory))
    defer { withExtendedLifetime(lock) {} }
    let directory = try StorageDirectory(directory.appending(path: "identity"))
    guard try replacesOther || !directory.names().contains(fileName) else {
      throw Failure.alreadyExists
    }
    let key = P256.Signing.PrivateKey()
    let name = try DistinguishedName { CommonName("XcodeLinuxCloud coordinator") }
    // The clock of a client may be a little behind.
    let start = now.addingTimeInterval(-60 * 60)
    // The default has 20 random bytes, which can become 21. RFC 5280 allows 20.
    var generator = SystemRandomNumberGenerator()
    let serialNumber = (0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) }
    let certificate = try Certificate(
      version: .v3, serialNumber: .init(bytes: serialNumber), publicKey: .init(key.publicKey),
      notValidBefore: start, notValidAfter: start.addingTimeInterval(validity),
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
    // Needs no lock, because it deletes nothing, and the file appears completely or not at all. So
    // it does not matter whether another command loads the identity at the same time.
    let url = directory.appending(path: "identity")
    guard try FileDescriptor.exists(url.path(percentEncoded: false)) else { throw Failure.missing }
    let directory = try StorageDirectory(url, cleansUp: false)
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
