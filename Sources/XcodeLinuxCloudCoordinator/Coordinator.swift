import Foundation
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import ServiceLifecycle
import XcodeLinuxCloudCore

/// The whole service: the network for clients, and a socket for the owner.
public struct Coordinator: Sendable {
  /// Everything that the coordinator stores. Each part locks a directory of its own.
  public struct Directories: Sendable {
    let store: URL
    let access: URL
    let identity: URL

    /// - Parameter root: Only the user of the coordinator may have access. Its parent must exist.
    public init(root: URL) throws {
      _ = try StorageDirectory(root)
      store = root.appending(path: "store")
      access = root.appending(path: "access")
      identity = root.appending(path: "certificate")
    }
  }

  private let server: CoordinatorServer
  private let store: Store
  private let credentials: CredentialStore
  private let pairing: PairingDesk
  private let identity: CoordinatorIdentity
  private let address: ListenAddress
  private let controlDirectory: URL
  private let logger: Logger

  /// Creates the certificate. Call this once, when the coordinator is installed.
  public static func setUp(_ directories: Directories) throws -> CoordinatorIdentity {
    try CoordinatorIdentity.create(in: directories.identity)
  }

  /// - Parameter controlDirectory: Only the user of the coordinator may have access.
  public init(
    directories: Directories, controlDirectory: URL,
    configuration: CoordinatorServer.Configuration, logger: Logger
  ) throws {
    identity = try CoordinatorIdentity.load(from: directories.identity)
    store = try Store(directory: directories.store, limits: configuration.limits)
    credentials = try CredentialStore(directory: directories.access)
    pairing = PairingDesk(credentials: credentials)
    server = CoordinatorServer(
      configuration: configuration, identity: identity, store: store, credentials: credentials,
      pairing: pairing, logger: logger)
    address = configuration.address
    // Refuses a directory that others can enter. The socket itself is open to everybody.
    _ = try StorageDirectory(controlDirectory)
    self.controlDirectory = controlDirectory
    self.logger = logger
  }

  static func controlSocket(in directory: URL) -> String {
    directory.appending(path: "control.sock").path(percentEncoded: false)
  }

  /// Serves until the process gets SIGTERM or SIGINT, or the task is cancelled.
  ///
  /// - Parameter onRunning: Called with the port when clients and the owner can connect.
  public func run(onRunning: @escaping @Sendable (Int) async -> Void = { _ in }) async throws {
    if identity.expiresSoon() {
      logger.warning(
        "The certificate expires soon. Replace it, and pair every client again",
        metadata: ["expires": "\(identity.expiresAt)"])
    }
    for dropped in store.droppedArtifacts {
      logger.warning(
        "Deleted a damaged artifact",
        metadata: [
          "artifact": "\(dropped.artifact.id)", "client": "\(dropped.artifact.client)",
          "reason": "\(dropped.reason)",
        ])
    }
    let (ports, continuation) = AsyncStream<Int>.makeStream()
    let network = try await server.application { continuation.yield($0) }
    let control = ControlService(
      ports: ports, path: Self.controlSocket(in: controlDirectory), logger: logger,
      onRunning: onRunning
    ) { [identity, address, pairing, credentials] port in
      ControlAPI(
        desk: pairing, credentials: credentials,
        endpoint: .init(
          address: address.description, port: port, certificate: identity.certificate))
    }
    try await ServiceGroup(
      services: [network, control], gracefulShutdownSignals: [.sigterm, .sigint], logger: logger
    ).run()
  }
}

/// Starts after the network, because the pairing text contains its port.
private struct ControlService: Service {
  let ports: AsyncStream<Int>
  let path: String
  let logger: Logger
  let onRunning: @Sendable (Int) async -> Void
  let api: @Sendable (Int) -> ControlAPI

  func run() async throws {
    var iterator = ports.cancelOnGracefulShutdown().makeAsyncIterator()
    guard let port = await iterator.next() else { return }
    try await Application(
      router: api(port).router(),
      server: .http1(
        configuration: .init(additionalChannelHandlers: [ConnectionGuard(stallTime: .minutes(1))])
      ),
      configuration: .init(address: .unixDomainSocket(path: path)),
      onServerRunning: { [onRunning] _ in await onRunning(port) }, logger: logger
    ).run()
  }
}
