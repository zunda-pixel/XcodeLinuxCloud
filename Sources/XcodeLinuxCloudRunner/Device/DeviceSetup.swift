import Crypto
import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// Prepares an iPhone for jobs: pairs it with this PC, and mounts the developer disk image (ADR-0007).
///
/// go-ios can report success although nothing happened (issue #43). Every step therefore succeeds only
/// if the iPhone says so afterwards.
public struct DeviceSetup: Sendable {
  public struct State: Hashable, Sendable {
    public let model: String
    public let version: String
    public let isLocked: Bool
    public let developerImage: DeveloperImage
  }

  public enum DeveloperImage: Hashable, Sendable {
    case mounted
    case missing
    /// The iPhone did not say. It may do so if it is locked.
    case unknown(String)
  }

  public enum Problem: Error, Hashable, Sendable, CustomStringConvertible {
    case notAnImage
    case notARootCertificate
    case imageNotMounted
    case locked

    public var description: String {
      switch self {
      case .notAnImage:
        """
        This is not a developer disk image that go-ios can mount. Name the directory with the file \
        BuildManifest.plist, usually "Restore". Every user must be able to read its files.
        """
      case .notARootCertificate:
        """
        This is not the certificate "Apple Root CA". Download "Apple Inc. Root Certificate" from \
        https://www.apple.com/certificateauthority/
        """
      case .locked: "The iPhone is locked. Unlock it first."
      case .imageNotMounted: "go-ios reported no error, but the iPhone has no developer disk image."
      }
    }
  }

  /// SHA-256 of `Apple Root CA`, see ADR-0005.
  static let rootCertificate = "b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024"

  private let goIOS: GoIOS

  public init(_ goIOS: GoIOS) { self.goIOS = goIOS }

  /// Fails if the iPhone is not paired, because it tells a stranger nothing.
  public func state() async throws -> State {
    let info = try await goIOS.info(timeout: .seconds(20))
    let image: DeveloperImage
    do {
      image = try await goIOS.hasDeveloperImage(timeout: .seconds(20)) ? .mounted : .missing
    } catch let error as GoIOS.Problem { image = .unknown(error.description) }
    return State(
      model: info.model, version: info.version, isLocked: info.isLocked, developerImage: image)
  }

  /// Waits until a person has accepted on the iPhone.
  ///
  /// - Parameter pause: go-ios asks again after this time, because it may end before the answer.
  public func pair(within limit: Duration = .seconds(120), pause: Duration = .seconds(3))
    async throws
  {
    let end = ContinuousClock.now + limit
    while true {
      var problem: (any Error)?
      do { try await goIOS.pair(timeout: .seconds(60)) } catch let error as GoIOS.Problem {
        problem = error
      }
      do {
        _ = try await goIOS.info(timeout: .seconds(20))
        return
      } catch let error as GoIOS.Problem {
        // What `pair` says is closer to the cause.
        guard ContinuousClock.now < end else { throw problem ?? error }
      }
      try await Task.sleep(for: pause)
    }
  }

  /// go-ios asks a server of Apple for a signature, so this needs a connection to it.
  ///
  /// - Parameters:
  ///   - image: The directory with `BuildManifest.plist`.
  ///   - certificate: `Apple Root CA`, as Apple offers it or as PEM. Ubuntu does not trust it, so
  ///     go-ios gets it for this command, and nothing else (issue #46).
  ///   - directory: A private directory that is empty.
  public func mount(_ image: URL, certificate: URL, directory: URL) async throws {
    let manifest = image.appending(path: "BuildManifest.plist").path(percentEncoded: false)
    guard (try? FileDescriptor.openForReading(manifest)) != nil else { throw Problem.notAnImage }
    let trust = try Self.trust(certificate, in: directory)
    try await goIOS.mountImage(image, trust: trust, timeout: .seconds(300))
    guard try await goIOS.hasDeveloperImage(timeout: .seconds(20)) else {
      throw Problem.imageNotMounted
    }
  }

  /// Writes the checked certificate to a new file. The original could change after the check.
  static func trust(_ certificate: URL, in directory: URL) throws -> GoIOS.Trust {
    let file = try FileDescriptor.openForReading(certificate.path(percentEncoded: false))
    let data = Data(try file.read(upTo: 100_000))
    guard let bytes = certificateBytes(in: data),
      ContentDigest(SHA256.hash(data: bytes)).hexadecimal == rootCertificate
    else { throw Problem.notARootCertificate }
    let copy = directory.appending(path: "root.pem")
    let text = bytes.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    try FileDescriptor.create(copy.path(percentEncoded: false)).write(
      Data("-----BEGIN CERTIFICATE-----\n\(text)\n-----END CERTIFICATE-----\n".utf8))
    let empty = directory.appending(path: "empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
    return GoIOS.Trust(file: copy, emptyDirectory: empty)
  }

  /// The only certificate in the file.
  private static func certificateBytes(in data: Data) -> Data? {
    guard data.starts(with: Data("-----BEGIN CERTIFICATE-----".utf8)) else { return data }
    let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
    guard lines.last == "-----END CERTIFICATE-----" else { return nil }
    return Data(base64Encoded: lines.dropFirst().dropLast().joined())
  }
}
