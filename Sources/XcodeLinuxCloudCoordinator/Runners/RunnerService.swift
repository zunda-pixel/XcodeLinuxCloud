import Foundation
import Hummingbird
import HummingbirdCore
import Logging
import NIOConcurrencyHelpers
import NIOCore
import ServiceLifecycle
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// A socket of its own for the runner on the same PC (ADR-0007). Nothing else is served here.
struct RunnerService: Service {
  let directory: URL
  let store: Store
  let desk: RunnerDesk
  let credentials: CredentialStore
  let limits: StoreLimits
  let logger: Logger

  static func socket(in directory: URL) -> String {
    directory.appending(path: "runner.sock").path(percentEncoded: false)
  }

  /// Creates the directory if it is missing. Whoever could write to it could take the place of the
  /// coordinator, so only its own user may.
  static func prepare(_ directory: URL) throws {
    let path = directory.path(percentEncoded: false)
    if try !FileDescriptor.exists(path) {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o750])
    }
    let status = try FileDescriptor.openDirectory(path).status()
    guard status.st_uid == geteuid(), status.st_mode & 0o027 == 0 else {
      throw Coordinator.Failure.unsafeRunnerDirectory(path)
    }
  }

  func run() async throws {
    let connections = RunnerConnections()
    await credentials.onRevocation { connections.close($0) }
    let router = Router(context: CoordinatorRequestContext.self)
    router.add(middleware: ErrorAnswers())
    router.add(
      middleware: RunnerAuthentication(credentials: credentials, connections: connections))
    RunnerAPI(store: store, desk: desk, limits: limits)
      .addRoutes(to: router.group("v1", context: RunnerRequestContext.self))
    let path = Self.socket(in: directory)
    try await Application(
      router: router,
      server: .http1(
        configuration: .init(
          additionalChannelHandlers: [ConnectionGuard(stallTime: .minutes(1))],
          idleTimeout: .minutes(1))),
      // A runner needs a few. Without a limit, a hostile one could take all file descriptors.
      configuration: .init(
        address: .unixDomainSocket(path: path),
        availableConnectionsDelegate: MaximumAvailableConnections(32)),
      onServerRunning: { [logger] _ in
        // Members of the group of the directory may connect. The token decides about the rest.
        if chmod(path, 0o660) != 0 {
          logger.error("The socket for runners could not be opened to its group")
        }
      }, logger: logger
    ).run()
  }
}

/// The open connections of each token, so that a revocation can close them (ADR-0007).
private final class RunnerConnections: Sendable {
  private let channels = NIOLockedValueBox<[ObjectIdentifier: (any Channel, CredentialID)]>([:])

  func add(_ channel: any Channel, _ credential: CredentialID) {
    let id = ObjectIdentifier(channel)
    let isNew = channels.withLockedValue {
      $0.updateValue((channel, credential), forKey: id) == nil
    }
    guard isNew else { return }
    channel.closeFuture.whenComplete { [channels] _ in
      _ = channels.withLockedValue { $0.removeValue(forKey: id) }
    }
  }

  func close(_ credential: CredentialID) {
    for (channel, owner) in channels.withLockedValue({ Array($0.values) }) where owner == credential
    {
      channel.close(promise: nil)
    }
  }
}

/// Like ``Authentication``, but without limits for strangers. Only the group of the runner can enter
/// the directory, and all connections share one limit.
private struct RunnerAuthentication: RouterMiddleware {
  let credentials: CredentialStore
  let connections: RunnerConnections

  func handle(
    _ request: Request, context: CoordinatorRequestContext,
    next: (Request, CoordinatorRequestContext) async throws -> Response
  ) async throws -> Response {
    let values = request.headers[values: .authorization]
    guard values.count == 1, let value = values.first, value.hasPrefix("Bearer "),
      let token = Secret(text: String(value.dropFirst("Bearer ".count))),
      let credential = await credentials.authenticate(
        token, onSuccess: { [connections] in connections.add(context.channel, $0.id) })
    else { throw APIError(.unauthorized) }
    var context = context
    context.credential = credential
    return try await next(request, context)
  }
}

/// Does the same thing again and again until the coordinator ends.
struct RepeatingService: Service {
  let pause: Duration
  let operation: @Sendable () async -> Void

  func run() async throws {
    await cancelWhenGracefulShutdown {
      while !Task.isCancelled {
        await operation()
        do { try await Task.sleep(for: pause) } catch { return }
      }
    }
  }
}
