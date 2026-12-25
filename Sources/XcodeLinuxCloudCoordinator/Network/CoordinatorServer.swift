import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import Logging
import NIOCore
import NIOHTTP1
import NIOSSL
import XcodeLinuxCloudCore

/// The service for clients in the home network: HTTP/1.1 over TLS 1.3 (ADR-0007).
public struct CoordinatorServer: Sendable {
  public struct Configuration: Sendable {
    public var address: PrivateAddress
    /// 0 lets the system choose.
    public var port: Int
    public var limits: StoreLimits
    public var uploadTime: UploadTime
    public var connections: Connections
    public var failures: Failures
    /// How long a connection may stay open while nothing arrives and nothing is being answered, or
    /// while the other side does not read its answers. The time for a body that arrives slowly is
    /// ``uploadTime``.
    public var idleTime: Duration
    /// After this time, the token of a newly paired client is revoked if the client has not used it.
    public var timeToUseToken: Duration

    /// How many connections may be open.
    public struct Connections: Hashable, Sendable {
      /// The next ones wait until another one ends.
      public var total: Int
      public var perAddress: Int
      /// Connections on which no valid token has arrived yet. More are closed at once. An address
      /// that has sent a valid token since the start does not need one of these places.
      public var strangers: Int
      public var strangersPerAddress: Int

      public init(
        total: Int = 64, perAddress: Int = 32, strangers: Int = 32, strangersPerAddress: Int = 8
      ) {
        self.total = total
        self.perAddress = perAddress
        self.strangers = strangers
        self.strangersPerAddress = strangersPerAddress
      }
    }

    /// After `free` requests without a valid token in one period, the answer to every further one
    /// from the same address waits.
    public struct Failures: Hashable, Sendable {
      public var free: Int
      public var period: Duration
      public var delay: Duration

      public init(
        free: Int = 10, period: Duration = .seconds(60), delay: Duration = .seconds(1)
      ) {
        self.free = free
        self.period = period
        self.delay = delay
      }
    }

    public init(
      address: PrivateAddress, port: Int, limits: StoreLimits,
      uploadTime: UploadTime = UploadTime(base: .seconds(30), bytesPerSecond: 1_000_000),
      connections: Connections = Connections(), failures: Failures = Failures(),
      idleTime: Duration = .seconds(30), timeToUseToken: Duration = .seconds(60)
    ) {
      self.address = address
      self.port = port
      self.limits = limits
      self.uploadTime = uploadTime
      self.connections = connections
      self.failures = failures
      self.idleTime = idleTime
      self.timeToUseToken = timeToUseToken
    }
  }

  private let configuration: Configuration
  private let identity: CoordinatorIdentity
  private let store: Store
  private let credentials: CredentialStore
  private let pairing: PairingDesk
  private let logger: Logger

  public init(
    configuration: Configuration, identity: CoordinatorIdentity, store: Store,
    credentials: CredentialStore, pairing: PairingDesk, logger: Logger
  ) {
    self.configuration = configuration
    self.identity = identity
    self.store = store
    self.credentials = credentials
    self.pairing = pairing
    self.logger = logger
  }

  /// Serves until the task is cancelled or the process gets a signal to end.
  ///
  /// - Parameter onRunning: Called with the port as soon as clients can connect.
  func run(onRunning: @escaping @Sendable (Int) async -> Void = { _ in }) async throws {
    try await application(onRunning: onRunning).runService()
  }

  func application(
    onRunning: @escaping @Sendable (Int) async -> Void
  ) async throws -> some ApplicationProtocol {
    // Workaround: creating this type for the first time on several threads at once can crash the Swift
    // runtime. https://github.com/zunda-pixel/XcodeLinuxCloud/issues/33
    _ = ByteToMessageHandler(HTTPRequestDecoder())
    let connections = ConnectionLimits(configuration.connections)
    await credentials.onRevocation { connections.close(credential: $0) }
    let tls = try tlsConfiguration()
    let http = HTTP1Channel.Configuration(
      additionalChannelHandlers: [
        ConnectionGuard(stallTime: TimeAmount(configuration.idleTime))
      ],
      idleTimeout: TimeAmount(configuration.idleTime),
      httpDecoderConfiguration: .init(
        maxHeaderFieldSize: 8 * 1024, maxHeaderListSize: 16 * 1024, maxHeaderFieldCount: 50))
    return Application(
      router: router(connections: connections),
      server: HTTPServerBuilder { responder in
        LimitedChannel(
          base: try TLSChannel(
            HTTP1Channel(responder: responder, configuration: http), tlsConfiguration: tls),
          limits: connections)
      },
      configuration: .init(
        address: .hostname(configuration.address.description, port: configuration.port),
        availableConnectionsDelegate: MaximumAvailableConnections(
          configuration.connections.total)),
      onServerRunning: { channel in await onRunning(channel.localAddress?.port ?? 0) },
      logger: logger)
  }

  private func router(connections: ConnectionLimits) -> Router<CoordinatorRequestContext> {
    let failures = FailedAttempts(configuration.failures)
    let router = Router(context: CoordinatorRequestContext.self)
    // The first one sees the errors of the others.
    router.add(middleware: ErrorAnswers())
    // A middleware applies only to the routes that come after it. So this one needs no token.
    let pairing = PairingAPI(
      desk: pairing, credentials: credentials, failures: failures,
      timeToUse: configuration.timeToUseToken)
    router.post("v1/pairing", use: pairing.pair)
    router.add(
      middleware: Authentication(
        credentials: credentials, connections: connections, failures: failures))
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
