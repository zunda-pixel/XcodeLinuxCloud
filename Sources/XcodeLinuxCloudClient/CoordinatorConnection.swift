import AsyncHTTPClient
import Foundation
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import NIOSSL
import XcodeLinuxCloudCore

/// Talks to one coordinator, whose certificate it has pinned (ADR-0007).
public struct CoordinatorConnection: Sendable {
  private static let maximumAnswer = 16 << 20

  private let coordinator: PairedCoordinator
  private let http: HTTPClient

  /// Runs the operation with a connection and closes it afterwards.
  public static func withConnection<Result: Sendable>(
    to coordinator: PairedCoordinator,
    _ operation: @Sendable (CoordinatorConnection) async throws -> Result
  ) async throws -> Result {
    let connection = try CoordinatorConnection(coordinator)
    do {
      let result = try await operation(connection)
      try await connection.http.shutdown()
      return result
    } catch {
      try? await connection.http.shutdown()
      throw error
    }
  }

  private init(_ coordinator: PairedCoordinator) throws {
    self.coordinator = coordinator
    var tls = TLSConfiguration.makeClientConfiguration()
    tls.trustRoots = .certificates(
      try NIOSSLCertificate.fromPEMBytes(Array(coordinator.certificate.utf8)))
    tls.certificateVerification = .fullVerification
    tls.minimumTLSVersion = .tlsv13
    var configuration = HTTPClient.Configuration(tlsConfiguration: tls)
    // Verifies the fixed name of the certificate, although the address of the PC may change.
    configuration.dnsOverride = [PairingText.hostName: coordinator.address.description]
    configuration.redirectConfiguration = .disallow
    configuration.connectionPool.retryConnectionEstablishment = false
    configuration.timeout.connect = .seconds(10)
    configuration.httpVersion = .http1Only
    // Not Network.framework, which macOS uses by default. This way, the certificate is verified in
    // the same way everywhere.
    http = HTTPClient(
      eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton),
      configuration: configuration)
  }

  // MARK: Pairing

  /// Presents the secret and waits for the owner.
  ///
  /// This must not be repeated. The coordinator takes a second request for somebody else's and ends
  /// the pairing.
  ///
  /// - Parameter onCode: Shows the code that the owner has to type on the PC.
  public func pair(
    _ secret: Secret, name: MachineName, onCode: @Sendable (PairingCode) -> Void
  ) async throws -> Secret {
    let nonce = PairingNonce()
    let body = try APICoding.encode(PairingRequest(secret: secret, nonce: nonce, name: name))
    let response = try await execute(.POST, "v1/pairing", token: nil, body: body)
    guard response.status == .ok else {
      throw ClientFailure.pairing(try await error(response).code)
    }
    let lines = response.body.map(\.readableBytesView).byteLines(upTo: 1 << 16)
    var hasCode = false
    do {
      for try await line in lines {
        switch try Self.decode(PairingAnswer.self, from: Data(line.utf8)) {
        case .nonce(let other) where !hasCode:
          hasCode = true
          onCode(PairingCode(secret: secret, clientNonce: nonce, coordinatorNonce: other))
        case .token(let token) where hasCode: return token
        case .failed(let code): throw ClientFailure.pairing(code)
        case .nonce, .token: throw ClientFailure.unexpectedAnswer
        }
      }
    } catch let failure as ClientFailure { throw failure } catch {
      try Task.checkCancellation()
      throw unreachable(error)
    }
    throw ClientFailure.unexpectedAnswer
  }

  // MARK: Jobs

  public func jobs(token: Secret) async throws -> [JobSummary] {
    try await send(.GET, "v1/jobs", token: token, answer: [JobSummary].self)
  }

  public func job(_ id: JobID, token: Secret) async throws -> JobStatus {
    try await send(.GET, "v1/jobs/\(id)", token: token, answer: JobStatus.self)
  }

  public func cancel(_ id: JobID, token: Secret) async throws -> Job.CancellationDecision {
    try await send(
      .POST, "v1/jobs/\(id)/cancellation", token: token, answer: JobCancellation.self
    ).decision
  }

  // MARK: Requests

  private func send<Answer: Decodable>(
    _ method: HTTPMethod, _ path: String, token: Secret, answer: Answer.Type
  ) async throws -> Answer {
    let response = try await execute(method, path, token: token, body: nil)
    guard (200..<300).contains(response.status.code) else {
      throw ClientFailure.refused(try await error(response))
    }
    return try Self.decode(answer, from: try await collect(response))
  }

  /// The time limit covers only the beginning of the answer. That of a pairing goes on while the
  /// owner decides.
  private func execute(
    _ method: HTTPMethod, _ path: String, token: Secret?, body: Data?
  ) async throws -> HTTPClientResponse {
    var request = HTTPClientRequest(
      url: "https://\(PairingText.hostName):\(coordinator.port)/\(path)")
    request.method = method
    if let token { request.headers.add(name: "Authorization", value: "Bearer \(token.text)") }
    request.body = body.map { .bytes($0) }
    do {
      return try await http.execute(request, timeout: .seconds(30))
    } catch {
      try Task.checkCancellation()
      throw unreachable(error)
    }
  }

  private func collect(_ response: HTTPClientResponse) async throws -> Data {
    do {
      return Data(try await response.body.collect(upTo: Self.maximumAnswer).readableBytesView)
    } catch is NIOTooManyBytesError {
      throw ClientFailure.unexpectedAnswer
    } catch {
      try Task.checkCancellation()
      throw unreachable(error)
    }
  }

  private func error(_ response: HTTPClientResponse) async throws -> APIError {
    try Self.decode(APIError.self, from: try await collect(response))
  }

  private func unreachable(_ error: any Error) -> ClientFailure {
    .unreachable(coordinator, reason: String(describing: error))
  }

  private static func decode<Value: Decodable>(
    _ type: Value.Type, from data: Data
  ) throws -> Value {
    do { return try APICoding.decode(type, from: data) } catch {
      throw ClientFailure.unexpectedAnswer
    }
  }
}
