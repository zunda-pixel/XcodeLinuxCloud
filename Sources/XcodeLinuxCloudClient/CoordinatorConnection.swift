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

  struct TimeLimits {
    /// A little more than the coordinator allows for a pairing.
    var pairing = Duration.seconds(11 * 60)
    /// For an answer after its beginning.
    var answer = Duration.seconds(60)
    /// For other commands of this machine that upload at the same time.
    var otherUploads = Duration.seconds(10 * 60)
    var pauseBetweenAttempts = Duration.seconds(1)
  }

  private let coordinator: PairedCoordinator
  let limits: TimeLimits
  private let http: HTTPClient

  /// Runs the operation with a connection and closes it afterwards.
  public static func withConnection<Result: Sendable>(
    to coordinator: PairedCoordinator,
    _ operation: @Sendable (CoordinatorConnection) async throws -> Result
  ) async throws -> Result {
    try await withConnection(to: coordinator, limits: TimeLimits(), operation)
  }

  static func withConnection<Result: Sendable>(
    to coordinator: PairedCoordinator, limits: TimeLimits,
    _ operation: @Sendable (CoordinatorConnection) async throws -> Result
  ) async throws -> Result {
    let connection = try CoordinatorConnection(coordinator, limits: limits)
    do {
      let result = try await operation(connection)
      // An error here would hide the result, although the coordinator has already acted on it.
      try? await connection.http.shutdown()
      return result
    } catch {
      try? await connection.http.shutdown()
      throw error
    }
  }

  private init(_ coordinator: PairedCoordinator, limits: TimeLimits) throws {
    self.coordinator = coordinator
    self.limits = limits
    var tls = TLSConfiguration.makeClientConfiguration()
    guard
      let certificates = try? NIOSSLCertificate.fromPEMBytes(Array(coordinator.certificate.utf8)),
      certificates.count == 1
    else { throw ClientFailure.damagedCertificate }
    tls.trustRoots = .certificates(certificates)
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
    _ secret: Secret, name: MachineName, onCode: @escaping @Sendable (PairingCode) -> Void
  ) async throws -> Secret {
    let nonce = PairingNonce()
    let body = try APICoding.encode(PairingRequest(secret: secret, nonce: nonce, name: name))
    let response = try await execute(.POST, "v1/pairing", token: nil, body: .bytes(body))
    guard response.status == .ok else {
      throw ClientFailure.pairing(try await error(response).code)
    }
    let lines = response.body.map(\.readableBytesView).byteLines(upTo: 1 << 16)
    do {
      // The other side could fall silent without closing the connection.
      let token = try await withTimeout(limits.pairing) {
        try await Self.token(in: lines) {
          onCode(PairingCode(secret: secret, clientNonce: nonce, coordinatorNonce: $0))
        }
      }
      guard let token else { throw ClientFailure.pairing(.pairingExpired) }
      return token
    } catch let failure as ClientFailure { throw failure } catch is LineTooLong {
      throw ClientFailure.unexpectedAnswer
    } catch {
      try Task.checkCancellation()
      throw unreachable(error)
    }
  }

  private static func token(
    in lines: AsyncThrowingStream<String, any Error>, onNonce: (PairingNonce) -> Void
  ) async throws -> Secret {
    var hasNonce = false
    for try await line in lines {
      switch try decode(PairingAnswer.self, from: Data(line.utf8)) {
      case .nonce(let nonce) where !hasNonce:
        hasNonce = true
        onNonce(nonce)
      case .token(let token) where hasNonce: return token
      case .failed(let code): throw ClientFailure.pairing(code)
      case .nonce, .token: throw ClientFailure.unexpectedAnswer
      }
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
    return try await self.answer(answer, of: response)
  }

  func answer<Answer: Decodable>(
    _ type: Answer.Type, of response: HTTPClientResponse
  ) async throws -> Answer {
    try Self.decode(type, from: try await collect(response))
  }

  /// The time limit covers sending the request and the beginning of the answer. That of a pairing
  /// goes on while the owner decides.
  func execute(
    _ method: HTTPMethod, _ path: String, token: Secret?, body: HTTPClientRequest.Body?,
    timeout: TimeAmount = .seconds(30)
  ) async throws -> HTTPClientResponse {
    var request = HTTPClientRequest(
      url: "https://\(PairingText.hostName):\(coordinator.port)/\(path)")
    request.method = method
    if let token { request.headers.add(name: "Authorization", value: "Bearer \(token.text)") }
    request.body = body
    do {
      return try await http.execute(request, timeout: timeout)
    } catch let problem as ProductsProblem {
      // From reading the file that is the body.
      throw problem
    } catch {
      try Task.checkCancellation()
      throw unreachable(error)
    }
  }

  func collect(_ response: HTTPClientResponse) async throws -> Data {
    do {
      let body = try await withTimeout(limits.answer) {
        try await response.body.collect(upTo: Self.maximumAnswer)
      }
      guard let body else { throw unreachable(TimeLimit()) }
      return Data(body.readableBytesView)
    } catch let failure as ClientFailure {
      throw failure
    } catch is NIOTooManyBytesError {
      throw ClientFailure.unexpectedAnswer
    } catch {
      try Task.checkCancellation()
      throw unreachable(error)
    }
  }

  func error(_ response: HTTPClientResponse) async throws -> APIError {
    try Self.decode(APIError.self, from: try await collect(response))
  }

  private struct TimeLimit: Error, CustomStringConvertible {
    var description: String { "The answer did not end in time" }
  }

  private func unreachable(_ error: any Error) -> ClientFailure {
    if case NIOSSLError.handshakeFailed(let reason) = error,
      String(describing: reason).contains("CERTIFICATE_VERIFY_FAILED")
    {
      return .otherCertificate(coordinator)
    }
    return .unreachable(coordinator, reason: String(describing: error))
  }

  private static func decode<Value: Decodable>(
    _ type: Value.Type, from data: Data
  ) throws -> Value {
    do { return try APICoding.decode(type, from: data) } catch {
      throw ClientFailure.unexpectedAnswer
    }
  }
}
