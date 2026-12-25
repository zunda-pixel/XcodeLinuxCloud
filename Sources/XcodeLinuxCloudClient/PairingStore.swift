import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// Keeps the coordinator with which this machine is paired, and its token.
public struct PairingStore: Sendable {
  private static let coordinatorFile = "coordinator.json"
  private static let formatVersion = 1

  private struct Content: Codable {
    let formatVersion: Int
    let coordinator: PairedCoordinator
  }

  private let url: URL
  private let tokens: any TokenStore

  /// - Parameter directory: Only this user may have access. It is created if it is missing.
  public init(directory: URL) {
    url = directory
    #if canImport(Security)
      tokens = KeychainTokenStore()
    #else
      tokens = FileTokenStore(directory: directory)
    #endif
  }

  init(directory: URL, tokens: any TokenStore) {
    url = directory
    self.tokens = tokens
  }

  /// The usual place: `$XDG_CONFIG_HOME/xlc` or `~/.config/xlc`.
  public static func standard(environment: [String: String]) -> PairingStore {
    let base =
      environment["XDG_CONFIG_HOME"].flatMap { $0.hasPrefix("/") ? URL(filePath: $0) : nil }
      ?? URL.homeDirectory.appending(path: ".config")
    return PairingStore(directory: base.appending(path: "xlc"))
  }

  /// Returns `nil` if this machine is not paired.
  public func load() throws -> (coordinator: PairedCoordinator, token: Secret)? {
    guard try FileDescriptor.exists(url.path(percentEncoded: false)) else { return nil }
    let directory = try StorageDirectory(url)
    guard try directory.names().contains(Self.coordinatorFile) else { return nil }
    let content = try APICoding.decode(
      Content.self, from: try directory.read(Self.coordinatorFile))
    guard content.formatVersion == Self.formatVersion else {
      throw PairingStoreError.unknownFormatVersion(content.formatVersion)
    }
    guard let token = try tokens.load(for: content.coordinator) else { return nil }
    return (content.coordinator, token)
  }

  /// Keeps the token first, so that an interruption leaves no coordinator without one.
  public func save(_ coordinator: PairedCoordinator, token: Secret) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let directory = try StorageDirectory(url)
    try tokens.save(token, for: coordinator)
    let content = Content(formatVersion: Self.formatVersion, coordinator: coordinator)
    try directory.write(APICoding.encode(content), to: Self.coordinatorFile, at: Date())
  }

  /// Forgets the coordinator and the token. The coordinator still accepts the token until the owner
  /// revokes it there.
  public func remove() throws {
    guard let (coordinator, _) = try load() else { throw ClientFailure.notPaired }
    try tokens.remove(for: coordinator)
    try StorageDirectory(url).remove(Self.coordinatorFile)
  }
}

public enum PairingStoreError: Error, Hashable, Sendable, CustomStringConvertible {
  case unknownFormatVersion(Int)
  case keychain(Int32)

  public var description: String {
    switch self {
    case .unknownFormatVersion(let version):
      "The stored pairing has the format \(version), which only a newer version knows."
    case .keychain(let status): "The Keychain answered with the error \(status)."
    }
  }
}

/// Keeps a token where only this user can read it.
protocol TokenStore: Sendable {
  func load(for coordinator: PairedCoordinator) throws -> Secret?
  func save(_ token: Secret, for coordinator: PairedCoordinator) throws
  func remove(for coordinator: PairedCoordinator) throws
}

/// For Linux, which has no Keychain. The directory and the file are private to this user.
struct FileTokenStore: TokenStore {
  private static let name = "token"

  let directory: URL

  func load(for coordinator: PairedCoordinator) throws -> Secret? {
    let directory = try StorageDirectory(directory)
    guard try directory.names().contains(Self.name) else { return nil }
    return Secret(text: String(decoding: try directory.read(Self.name), as: UTF8.self))
  }

  func save(_ token: Secret, for coordinator: PairedCoordinator) throws {
    try StorageDirectory(directory).write(Data(token.text.utf8), to: Self.name, at: Date())
  }

  func remove(for coordinator: PairedCoordinator) throws {
    try StorageDirectory(directory).remove(Self.name)
  }
}
