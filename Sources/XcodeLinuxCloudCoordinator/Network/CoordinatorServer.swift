import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import Logging
import NIOCore
import NIOSSL
import XcodeLinuxCloudCore

/// The service for clients in the home network: HTTP/1.1 over TLS 1.3 (ADR-0007).
public struct CoordinatorServer: Sendable {
  public struct Configuration: Sendable {
    public var address: ListenAddress
    /// 0 lets the system choose.
    public var port: Int
    public var limits: StoreLimits
    public var uploadTime: UploadTime
    /// Open connections of all clients.
    public var connections: Int
    /// How long a connection may stay open while nothing arrives and nothing is being answered, or
    /// while the other side does not read its answers. The time for a body that arrives slowly is
    /// ``uploadTime``.
    public var idleTime: Duration

    public init(
      address: ListenAddress, port: Int, limits: StoreLimits,
      uploadTime: UploadTime = UploadTime(base: .seconds(30), bytesPerSecond: 1_000_000),
      connections: Int = 64, idleTime: Duration = .seconds(30)
    ) {
      self.address = address
      self.port = port
      self.limits = limits
      self.uploadTime = uploadTime
      self.connections = connections
      self.idleTime = idleTime
    }
  }

  private let configuration: Configuration
  private let identity: CoordinatorIdentity
  private let store: Store
  private let credentials: CredentialStore
  private let logger: Logger

  public init(
    configuration: Configuration, identity: CoordinatorIdentity, store: Store,
    credentials: CredentialStore, logger: Logger
  ) {
    self.configuration = configuration
    self.identity = identity
    self.store = store
    self.credentials = credentials
    self.logger = logger
  }

  /// Serves until the task is cancelled or the process gets a signal to end.
  ///
  /// - Parameter onRunning: Called with the port as soon as clients can connect.
  public func run(onRunning: @escaping @Sendable (Int) async -> Void = { _ in }) async throws {
    let application = Application(
      router: router(),
      server: try .tls(
        .http1(
          configuration: .init(
            additionalChannelHandlers: [
              ConnectionGuard(stallTime: TimeAmount(configuration.idleTime))
            ],
            idleTimeout: TimeAmount(configuration.idleTime),
            httpDecoderConfiguration: .init(
              maxHeaderFieldSize: 8 * 1024, maxHeaderListSize: 16 * 1024,
              maxHeaderFieldCount: 50))),
        tlsConfiguration: tlsConfiguration()),
      configuration: .init(
        address: .hostname(configuration.address.description, port: configuration.port),
        availableConnectionsDelegate: MaximumAvailableConnections(configuration.connections)),
      onServerRunning: { channel in await onRunning(channel.localAddress?.port ?? 0) },
      logger: logger)
    try await application.runService()
  }

  func router() -> Router<CoordinatorRequestContext> {
    let router = Router(context: CoordinatorRequestContext.self)
    // The first one sees the errors of the others.
    router.add(middleware: ErrorAnswers())
    router.add(middleware: Authentication(credentials: credentials))
    let api = ClientAPI(
      store: store, limits: configuration.limits, uploadTime: configuration.uploadTime)
    api.addRoutes(to: router.group("v1", context: ClientRequestContext.self))
    return router
  }

  private func tlsConfiguration() throws -> TLSConfiguration {
    let certificates = try NIOSSLCertificate.fromPEMBytes(Array(identity.certificate.utf8))
    let key = try NIOSSLPrivateKey(bytes: Array(identity.privateKey.utf8), format: .pem)
    var tls = TLSConfiguration.makeServerConfiguration(
      certificateChain: certificates.map { .certificate($0) }, privateKey: .privateKey(key))
    tls.minimumTLSVersion = .tlsv13
    return tls
  }
}
