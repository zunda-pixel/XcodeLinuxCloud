import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

#if canImport(Security)
  import Security
#endif

/// Keeps the coordinator with which this machine is paired, and its token.
public struct PairingStore: Sendable {
  private static let coordinatorFile = "coordinator.json"
  private static let formatVersion = 1

  private struct Header: Decodable {
    let formatVersion: Int
  }

  private struct Content: Codable {
    let formatVersion: Int
    let coordinator: PairedCoordinator
  }

  /// Contains the lock.
  let url: URL
  /// Contains the files. Commands that only read do not take the lock and delete nothing.
  private var filesURL: URL { url.appending(path: "pairing") }
  private let tokens: any TokenStore

  /// - Parameter directory: Only this user may have access. It is created if it is missing.
  public init(directory: URL) {
    #if canImport(Security)
      self.init(directory: directory, tokens: KeychainTokenStore())
    #else
      self.init(directory: directory, tokens: FileTokenStore())
    #endif
  }

  init(directory: URL, tokens: any TokenStore) {
    url = directory
    self.tokens = tokens
  }

  /// The usual place: `$XDG_CONFIG_HOME/xlc` or `~/.config/xlc`.
  public static func standard(environment: [String: String]) -> PairingStore {
    func directory(_ name: String) -> URL? {
      environment[name].flatMap { $0.hasPrefix("/") ? URL(filePath: $0) : nil }
    }
    let base =
      directory("XDG_CONFIG_HOME")
      ?? (directory("HOME") ?? URL.homeDirectory).appending(path: ".config")
    return PairingStore(directory: base.appending(path: "xlc"))
  }

  /// Returns `nil` if this machine is not paired.
  public func load() throws -> (coordinator: PairedCoordinator, token: Secret)? {
    guard try FileDescriptor.exists(filesURL.path(percentEncoded: false)) else { return nil }
    try checkParents()
    do { return try load(from: StorageDirectory(filesURL, cleansUp: false)) } catch let error
      as SystemError where error.code == ENOENT
    {
      // "xlc unpair" ran at the same time.
      return nil
    }
  }

  /// Everybody who can write to the directory above could replace this one. A group is accepted,
  /// because Ubuntu gives every user a group of their own that can write to new directories.
  private func checkParents() throws {
    let parent = url.deletingLastPathComponent().path(percentEncoded: false)
    let mode = try FileDescriptor.openDirectory(parent).status().st_mode
    // In a directory with the sticky bit, such as /tmp, only the owner can replace something.
    guard mode & 0o002 == 0 || mode & 0o1000 != 0 else {
      throw PairingStoreError.unsafeParent(parent)
    }
    _ = try StorageDirectory(url, cleansUp: false)
  }

  private func load(
    from directory: StorageDirectory
  ) throws -> (coordinator: PairedCoordinator, token: Secret)? {
    guard try directory.names().contains(Self.coordinatorFile) else { return nil }
    let data = try directory.read(Self.coordinatorFile)
    // The version comes first, because the rest may look different in another one.
    guard let header = try? APICoding.decode(Header.self, from: data) else {
      throw PairingStoreError.damaged
    }
    guard header.formatVersion == Self.formatVersion else {
      throw PairingStoreError.unknownFormatVersion(header.formatVersion)
    }
    guard let content = try? APICoding.decode(Content.self, from: data) else {
      throw PairingStoreError.damaged
    }
    guard let token = try tokens.load(for: content.coordinator, in: directory) else { return nil }
    return (content.coordinator, token)
  }

  /// The right to change the stored pairing. Nobody else has it for as long as this exists.
  public struct Change: Sendable {
    private let lock: DirectoryLock
    private let directory: StorageDirectory
    private let store: PairingStore

    fileprivate init(_ store: PairingStore) throws {
      self.store = store
      try FileManager.default.createDirectory(
        at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
      _ = try StorageDirectory(store.url, cleansUp: false)
      try store.checkParents()
      lock = try DirectoryLock(in: StorageDirectory(store.url, cleansUp: false))
      directory = try StorageDirectory(store.filesURL)
    }

    public func load() throws -> (coordinator: PairedCoordinator, token: Secret)? {
      try store.load(from: directory)
    }

    /// Keeps the token first, so that an interruption leaves no coordinator without one.
    public func save(_ coordinator: PairedCoordinator, token: Secret) throws {
      do {
        // What an interruption may have left behind.
        _ = try store.tokens.removeAll(in: directory)
        try store.tokens.save(token, for: coordinator, in: directory)
        let content = Content(formatVersion: PairingStore.formatVersion, coordinator: coordinator)
        try directory.write(
          APICoding.encode(content), to: PairingStore.coordinatorFile, at: Date())
      } catch {
        _ = try? store.tokens.removeAll(in: directory)
        throw error
      }
    }

    /// Forgets the coordinator and the token, also if they are damaged or incomplete. The coordinator
    /// still accepts the token until the owner revokes it there.
    public func remove() throws {
      let hadToken = try store.tokens.removeAll(in: directory)
      let hadCoordinator = try directory.names().contains(PairingStore.coordinatorFile)
      guard hadToken || hadCoordinator else { throw ClientFailure.notPaired }
      try directory.remove(PairingStore.coordinatorFile)
      try directory.synchronize()
    }
  }

  /// Fails if another command is changing the pairing.
  public func beginChange() throws -> Change {
    do { return try Change(self) } catch StorageError.alreadyInUse {
      throw PairingStoreError.alreadyChanging
    }
  }
}

public enum PairingStoreError: Error, Hashable, Sendable, CustomStringConvertible {
  case alreadyChanging
  case damaged
  case unsafeParent(String)
  case unknownFormatVersion(Int)
  case keychain(Int32)

  public var description: String {
    switch self {
    case .alreadyChanging: "Another command is pairing this machine at the moment."
    case .damaged: "The stored pairing is damaged. Run \"xlc unpair\", and pair this machine again."
    case .unsafeParent(let path): "Everybody can write to the directory \(path)."
    case .unknownFormatVersion(let version):
      "The stored pairing has the format \(version), which only a newer version knows."
    case .keychain(let status):
      "The Keychain answered with the error \(status)." + Self.explanation(of: status)
    }
  }

  private static func explanation(of status: Int32) -> String {
    #if canImport(Security)
      SecCopyErrorMessageString(status, nil).map { " \($0)" } ?? ""
    #else
      ""
    #endif
  }
}

/// Keeps a token where only this user can read it.
protocol TokenStore: Sendable {
  /// - Parameter directory: Contains the other files of the pairing.
  func load(for coordinator: PairedCoordinator, in directory: StorageDirectory) throws -> Secret?
  func save(
    _ token: Secret, for coordinator: PairedCoordinator, in directory: StorageDirectory) throws
  /// Removes every token, whatever coordinator it is for. Returns whether there was one.
  func removeAll(in directory: StorageDirectory) throws -> Bool
}

/// For Linux, which has no Keychain. The directory and the file are private to this user.
struct FileTokenStore: TokenStore {
  private static let prefix = "token-"

  /// Contains the digest of the certificate, so that a token can never reach another coordinator.
  private func name(for coordinator: PairedCoordinator) -> String {
    Self.prefix + ContentDigest(of: Data(coordinator.certificate.utf8)).hexadecimal
  }

  func load(for coordinator: PairedCoordinator, in directory: StorageDirectory) throws -> Secret? {
    let name = name(for: coordinator)
    guard try directory.names().contains(name) else { return nil }
    return Secret(text: String(decoding: try directory.read(name), as: UTF8.self))
  }

  func save(
    _ token: Secret, for coordinator: PairedCoordinator, in directory: StorageDirectory
  ) throws {
    try directory.write(Data(token.text.utf8), to: name(for: coordinator), at: Date())
  }

  func removeAll(in directory: StorageDirectory) throws -> Bool {
    let names = try directory.names().filter { $0.hasPrefix(Self.prefix) }
    for name in names { try directory.remove(name) }
    return !names.isEmpty
  }
}
