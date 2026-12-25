import AsyncHTTPClient
import Foundation
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import XcodeLinuxCloudCore

/// Talks to the running coordinator on the same PC.
public struct ControlClient: Sendable {
  public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
    /// The coordinator does not run, or this user may not reach it.
    case unreachable(String)
    case refused(String)

    public var description: String {
      switch self {
      case .unreachable(let reason):
        "The coordinator cannot be reached. Is it running, and may this user control it? (\(reason))"
      case .refused(let message): message
      }
    }
  }

  private let base: String

  /// - Parameter directory: The directory that contains the socket.
  public init(directory: URL) {
    let path = Coordinator.controlSocket(in: directory)
    // Everything in a URL that is not a letter or digit could have a meaning.
    base = "http+unix://\(path.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)"
  }

  // MARK: Tokens

  public func credentials() async throws -> [CredentialSummary] {
    try APICoding.decode([CredentialSummary].self, from: try await send(.GET, "credentials"))
  }

  public func revoke(_ id: CredentialID) async throws {
    _ = try await send(.DELETE, "credentials/\(id)")
  }

  public func revokeAll() async throws {
    _ = try await send(.DELETE, "credentials")
  }

  // MARK: Pairing

  public struct Handler: Sendable {
    /// Shows the text for the client. It contains a secret.
    public var showText: @Sendable (String) -> Void
    /// Asks for the code that the client shows. `nil` declines.
    ///
    /// The name comes from the client and proves nothing.
    public var askForCode: @Sendable (_ address: String, _ name: MachineName) async -> String?
    public var reportWrongCode: @Sendable () -> Void

    public init(
      showText: @escaping @Sendable (String) -> Void,
      askForCode: @escaping @Sendable (_ address: String, _ name: MachineName) async -> String?,
      reportWrongCode: @escaping @Sendable () -> Void
    ) {
      self.showText = showText
      self.askForCode = askForCode
      self.reportWrongCode = reportWrongCode
    }
  }

  /// Pairs one client. Returns `nil` if the owner declined.
  public func pair(_ handler: Handler) async throws -> CredentialSummary? {
    let response = try await execute(.POST, "pairing", body: nil)
    guard response.status == .ok else { throw try await failure(response) }
    var lines = response.body.lines.makeAsyncIterator()
    while let line = try await lines.next() {
      switch try APICoding.decode(PairingEvent.self, from: Data(line.utf8)) {
      case .opened(let text): handler.showText(text)
      case .failed(let error): throw Failure.refused(error.explanation)
      case .requested(let address, let name):
        while true {
          let code = await handler.askForCode(address, name)
          let answer = try await execute(
            .POST, "pairing/decision", body: APICoding.encode(PairingDecision(code: code)))
          if answer.status == .noContent { return nil }
          let data = Data(try await answer.body.collect(upTo: Self.maximumSize).readableBytesView)
          if answer.status == .ok {
            return try APICoding.decode(CredentialSummary.self, from: data)
          }
          let failure = try APICoding.decode(ControlFailure.self, from: data)
          guard failure.pairing == .wrongCode else { throw Failure.refused(failure.message) }
          handler.reportWrongCode()
        }
      }
    }
    throw Failure.refused("The coordinator ended the pairing.")
  }

  // MARK: Requests

  private static let maximumSize = 1 << 20

  /// Never shut down, because it lasts as long as the command.
  private static let http: HTTPClient = {
    var configuration = HTTPClient.Configuration()
    // Otherwise it would try forever if the coordinator does not run.
    configuration.connectionPool.retryConnectionEstablishment = false
    return HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration)
  }()

  private func send(_ method: HTTPMethod, _ path: String) async throws -> Data {
    let response = try await execute(method, path, body: nil)
    guard (200..<300).contains(response.status.code) else { throw try await failure(response) }
    return Data(try await response.body.collect(upTo: Self.maximumSize).readableBytesView)
  }

  private func execute(
    _ method: HTTPMethod, _ path: String, body: Data?
  ) async throws -> HTTPClientResponse {
    var request = HTTPClientRequest(url: "\(base)/\(path)")
    request.method = method
    request.body = body.map { .bytes($0) }
    do {
      // Waiting for a person has no time limit here. The coordinator has one.
      return try await Self.http.execute(request, deadline: .distantFuture)
    } catch {
      throw Failure.unreachable(String(describing: error))
    }
  }

  private func failure(_ response: HTTPClientResponse) async throws -> Failure {
    let data = Data(try await response.body.collect(upTo: Self.maximumSize).readableBytesView)
    return .refused(
      (try? APICoding.decode(ControlFailure.self, from: data).message)
        ?? "The coordinator answered with status \(response.status.code)")
  }
}

extension AsyncSequence where Element == ByteBuffer, Self: Sendable {
  /// The lines of a body as they arrive.
  fileprivate var lines: AsyncThrowingStream<String, any Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        var rest = ByteBuffer()
        do {
          for try await part in self {
            var part = part
            rest.writeBuffer(&part)
            while let index = rest.readableBytesView.firstIndex(of: UInt8(ascii: "\n")) {
              let line = rest.readString(length: index - rest.readerIndex) ?? ""
              rest.moveReaderIndex(forwardBy: 1)
              if !line.isEmpty { continuation.yield(line) }
            }
          }
          continuation.finish()
        } catch { continuation.finish(throwing: error) }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }
}
