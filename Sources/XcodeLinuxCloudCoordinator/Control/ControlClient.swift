import AsyncHTTPClient
import Foundation
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import XcodeLinuxCloudCore

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// Talks to the running coordinator on the same PC.
public struct ControlClient: Sendable {
  public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
    /// The coordinator does not run, or this user may not reach it.
    case unreachable(String)
    case refused(String)
    /// This is not a coordinator, or one of another version.
    case unexpected

    public var description: String {
      switch self {
      case .unreachable(let reason):
        "The coordinator cannot be reached. Is it running, and may this user control it? (\(reason))"
      case .refused(let message):
        // It could change what the terminal shows.
        String(
          String.UnicodeScalarView(
            message.unicodeScalars.filter { $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) })
        )
      case .unexpected: "The answer is not one of a coordinator of this version."
      }
    }
  }

  private let directory: URL

  /// - Parameter directory: The directory that contains the socket.
  public init(directory: URL) {
    self.directory = directory
  }

  /// The commands may run as root, so they must not trust a socket that anybody could have made.
  private func base() throws -> String {
    guard Coordinator.fitsSocketAddress(directory) else {
      throw Failure.refused(Coordinator.Failure.controlPathTooLong.description)
    }
    let socket = Coordinator.controlSocket(in: directory)
    do {
      let owner = try FileDescriptor.owner(
        ofPrivateDirectory: directory.path(percentEncoded: false), containingSocket: socket)
      guard owner == geteuid() || geteuid() == 0 else {
        throw SystemError("Opening the socket of another user", code: EACCES)
      }
    } catch {
      throw Failure.unreachable(String(describing: error))
    }
    // Everything in a URL that is not a letter or digit could have a meaning.
    return "http+unix://\(socket.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)"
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
    var id: UUID?
    while let line = try? await lines.next() {
      switch try APICoding.decode(PairingEvent.self, from: Data(line.utf8)) {
      case .opened(let new, let text):
        guard let pairing = PairingText(text: text) else { throw Failure.unexpected }
        id = new
        handler.showText(try pairing.text)
      case .failed(let error): throw Failure.refused(error.explanation)
      case .requested(let address, let name):
        guard (try? SocketAddress(ipAddress: address, port: 0)) != nil else {
          throw Failure.unexpected
        }
        while let id {
          let code = await handler.askForCode(address, name)
          let answer = try await execute(
            .POST, "pairing/decision", body: APICoding.encode(PairingDecision(id: id, code: code)))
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
    // Whoever answers must not be able to send this command to another place.
    configuration.redirectConfiguration = .disallow
    // Otherwise it would try forever if the coordinator does not run.
    configuration.connectionPool.retryConnectionEstablishment = false
    // Not the one that uses Network.framework on macOS. That would wait for a missing socket.
    return HTTPClient(
      eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton),
      configuration: configuration)
  }()

  private func send(_ method: HTTPMethod, _ path: String) async throws -> Data {
    let response = try await execute(method, path, body: nil)
    guard (200..<300).contains(response.status.code) else { throw try await failure(response) }
    return Data(try await response.body.collect(upTo: Self.maximumSize).readableBytesView)
  }

  private func execute(
    _ method: HTTPMethod, _ path: String, body: Data?
  ) async throws -> HTTPClientResponse {
    var request = HTTPClientRequest(url: "\(try base())/\(path)")
    request.method = method
    request.body = body.map { .bytes($0) }
    do {
      // Only until the answer begins. That of a pairing goes on while the owner decides.
      return try await Self.http.execute(request, timeout: .seconds(10))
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
