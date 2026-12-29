import Foundation
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import ServiceLifecycle
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// The whole service: the network for clients, and a socket for the owner.
public struct Coordinator: Sendable {
  /// Everything that the coordinator stores. Each part locks a directory of its own.
  public struct Directories: Sendable {
    let store: URL
    let access: URL
    let identity: URL

    /// - Parameter root: Only the user of the coordinator may have access. Its parent must exist.
    public init(root: URL) throws {
      _ = try StorageDirectory(root, cleansUp: false)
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
  private let address: PrivateAddress
  private let controlDirectory: URL
  private let controlLock: DirectoryLock
  private let runners: RunnerService
  private let runnerLock: DirectoryLock
  private let desk: RunnerDesk
  private let logger: Logger

  /// Creates the certificate. Call this once, when the coordinator is installed.
  public static func setUp(_ directories: Directories) throws -> CoordinatorIdentity {
    try CoordinatorIdentity.create(in: directories.identity)
  }

  /// Revokes every token and creates a new certificate, for example after somebody may have copied
  /// the key. The coordinator must not run.
  public static func replaceCertificate(
    _ directories: Directories
  ) throws -> CoordinatorIdentity {
    // First, because a crash between both must not leave a token that somebody has copied.
    let lock: DirectoryLock
    // The lock also shows that no coordinator runs, which would go on with the old key.
    do { lock = try CredentialStore.deleteAll(in: directories.access) } catch StorageError
      .alreadyInUse
    { throw Failure.stillRunning }
    defer { withExtendedLifetime(lock) {} }
    return try CoordinatorIdentity.replace(in: directories.identity)
  }

  /// - Parameters:
  ///   - controlDirectory: Only the user of the coordinator may have access.
  ///   - runnerDirectory: The runner may enter it, but only the coordinator may change it.
  public init(
    directories: Directories, controlDirectory: URL, runnerDirectory: URL,
    configuration: CoordinatorServer.Configuration, logger: Logger
  ) throws {
    try self.init(
      directories: directories, controlDirectory: controlDirectory,
      runnerDirectory: runnerDirectory, configuration: configuration, runners: .init(),
      logger: logger)
  }

  init(
    directories: Directories, controlDirectory: URL, runnerDirectory: URL,
    configuration: CoordinatorServer.Configuration, runners: RunnerDesk.Configuration,
    logger: Logger
  ) throws {
    // Its lock comes before the certificate. Otherwise a replacement in between could leave this
    // coordinator with the old key.
    credentials = try CredentialStore(directory: directories.access)
    identity = try CoordinatorIdentity.load(from: directories.identity)
    store = try Store(directory: directories.store, limits: configuration.limits)
    pairing = PairingDesk(credentials: credentials)
    server = CoordinatorServer(
      configuration: configuration, identity: identity, store: store, credentials: credentials,
      pairing: pairing, logger: logger)
    address = configuration.address
    guard Self.fitsSocketAddress(controlDirectory),
      RunnerService.socket(in: runnerDirectory).utf8.count < 104
    else { throw Failure.controlPathTooLong }
    try RunnerService.prepare(runnerDirectory)
    do {
      runnerLock = try DirectoryLock(
        file: runnerDirectory.appending(path: "lock").path(percentEncoded: false))
    } catch StorageError.alreadyInUse { throw Failure.runnerDirectoryInUse }
    desk = RunnerDesk(
      store: store, configuration: runners, logger: logger,
      pairedClients: { [credentials] in await credentials.clients() })
    self.runners = RunnerService(
      directory: runnerDirectory, store: store, desk: desk, credentials: credentials,
      limits: configuration.limits, logger: logger)
    // Refuses a directory that others can enter. The socket itself is open to everybody.
    // The lock keeps a second coordinator from taking over the socket. The owner would then control
    // that one without noticing.
    do {
      controlLock = try DirectoryLock(in: StorageDirectory(controlDirectory, cleansUp: false))
    } catch StorageError.alreadyInUse { throw Failure.controlDirectoryInUse }
    self.controlDirectory = controlDirectory
    self.logger = logger
  }

  public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
    case controlPathTooLong
    case controlDirectoryInUse
    case stillRunning
    case tokensRemain
    case unsafeRunnerDirectory(String)
    case foreignRunnerGroup(String)
    case runnerDirectoryInUse

    public var description: String {
      switch self {
      case .controlPathTooLong: "The path of the directory is too long for a socket."
      case .controlDirectoryInUse: "Another coordinator uses the same control directory."
      case .stillRunning: "The coordinator is running. Stop it first."
      case .tokensRemain:
        "Not every file in \"access/credentials\" could be deleted. Somebody may have changed it."
      case .runnerDirectoryInUse: "Another coordinator uses the same directory for runners."
      case .unsafeRunnerDirectory(let path):
        """
        The directory \(path) must belong to the user of the coordinator. Its group may only enter \
        and read it, and others must have no access. The mode 750 is right.
        """
      case .foreignRunnerGroup(let path):
        """
        The user of the coordinator must be a member of the group of \(path), so that it can open \
        the socket to the runner.
        """
      }
    }
  }

  /// The system stores at most 104 bytes on macOS and 108 on Linux, with a zero at the end.
  static func fitsSocketAddress(_ directory: URL) -> Bool {
    controlSocket(in: directory).utf8.count < 104
  }

  static func controlSocket(in directory: URL) -> String {
    directory.appending(path: "control.sock").path(percentEncoded: false)
  }

  /// Serves until the process gets SIGTERM or SIGINT, or the task is cancelled.
  ///
  /// - Parameter onRunning: Called with the port when clients and the owner can connect.
  public func run(onRunning: @escaping @Sendable (Int) async -> Void = { _ in }) async throws {
    for dropped in store.droppedArtifacts {
      logger.warning(
        "Deleted a damaged artifact",
        metadata: [
          "artifact": "\(dropped.artifact.id)", "client": "\(dropped.artifact.client)",
          "reason": "\(dropped.reason.summary)",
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
          address: address, port: port, certificate: identity.certificate))
    }
    var group = ServiceGroupConfiguration(
      services: [
        network, control, runners, CertificateWatch(identity: identity, logger: logger),
        RepeatingService(pause: .seconds(1)) { [desk] in await desk.checkTimes() },
        RepeatingService(pause: .seconds(60 * 60)) { [store, logger] in
          do { try await store.expire(.standard) } catch {
            logger.error("Something old could not be deleted", metadata: ["error": "\(error)"])
          }
        },
      ],
      gracefulShutdownSignals: [.sigterm, .sigint], logger: logger)
    // A slow upload could otherwise keep the service from ending. Everything on the disk is safe
    // at any moment (ADR-0008).
    group.maximumGracefulShutdownDuration = .seconds(20)
    group.maximumCancellationDuration = .seconds(10)
    try await ServiceGroup(configuration: group).run()
  }
}

/// Warns the owner in time, also if the service runs for months.
private struct CertificateWatch: Service {
  let identity: CoordinatorIdentity
  let logger: Logger

  func run() async throws {
    await cancelWhenGracefulShutdown {
      while true {
        if identity.expiresSoon() {
          logger.warning(
            "The certificate expires soon. Replace it with \"xlc-service replace-certificate --end-all-pairings\"",
            metadata: ["expires": "\(identity.expiresAt)"])
        }
        do { try await Task.sleep(for: .seconds(24 * 60 * 60)) } catch { return }
      }
    }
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

extension DroppedArtifact.Reason {
  /// Without the list of files, which can be long.
  fileprivate var summary: String {
    switch self {
    case .damaged(let rejection): "\(rejection)"
    case .missingFiles(let files): "\(files.count) files are missing"
    }
  }
}
