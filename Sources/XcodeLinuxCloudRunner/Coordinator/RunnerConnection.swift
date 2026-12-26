import AsyncHTTPClient
import Crypto
import Foundation
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// Talks to the coordinator on the same PC through its socket for runners (ADR-0009).
public struct RunnerConnection: Sendable {
  public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
    /// The coordinator does not run, or did not answer in time. The same request can succeed later.
    case unreachable(String)
    /// The socket belongs to somebody else, or others could replace it.
    case untrusted(String)
    case refused(APIError)
    /// This is not a coordinator, or one of another version.
    case unexpected
    /// A file of the artifact is not what the manifest says.
    case damagedFile(RelativePath)

    public var description: String {
      switch self {
      case .unreachable(let reason): "The coordinator cannot be reached: \(reason)"
      case .untrusted(let reason): "The socket of the coordinator is not safe: \(reason)"
      case .refused(let error):
        "The coordinator refused a request: \(error.code.rawValue)"
          + (error.detail.map { ", \($0.neutralizedForTerminal)" } ?? "")
      case .unexpected: "The answer is not one of a coordinator of this version"
      case .damagedFile(let path): "The file \(path) of the artifact is damaged"
      }
    }

    /// After a restart, the coordinator knows this process only when it has announced itself again.
    var isBeforeGreeting: Bool {
      if case .refused(let error) = self { error.code == .unknownSession } else { false }
    }

    /// Whether asking again can help.
    var isTemporary: Bool {
      switch self {
      case .unreachable: true
      case .refused(let error):
        // An earlier upload of the same log can still be open for a moment.
        error.code == .unavailable || error.code == .internalError
          || error.code == .limitReached && error.limit == .uploads
      case .untrusted, .unexpected, .damagedFile: false
      }
    }
  }

  private let socket: String
  private let directory: String
  private let token: Secret
  private let owner: uid_t
  let session: RunnerSessionID

  /// - Parameters:
  ///   - directory: The directory with the socket.
  ///   - owner: The user of the coordinator. By default, that is the same one as for this process.
  public init(
    directory: URL, token: Secret, owner: uid_t = geteuid(),
    session: RunnerSessionID = RunnerSessionID()
  ) {
    self.owner = owner
    self.directory = directory.path(percentEncoded: false)
    socket = directory.appending(path: "runner.sock").path(percentEncoded: false)
    self.token = token
    self.session = session
  }

  // MARK: Instructions

  /// Announces this process. The coordinator gives up everything else that it had given to this
  /// runner.
  func begin(active: [AttemptReference] = []) async throws {
    try await send(.PUT, "", try APICoding.encode(RunnerGreeting(active: active)))
  }

  /// Waits up to about 20 seconds for something to do.
  func instructions(_ poll: RunnerPoll) async throws -> RunnerInstructions {
    try await send(.POST, "/poll", try APICoding.encode(poll), timeout: .seconds(40))
  }

  // MARK: Artifacts

  func manifest(_ attempt: AttemptReference, id: ContentDigest) async throws -> ArtifactManifest {
    let limits = ArtifactManifest.Limits.standard
    let data = try await data(
      .GET, path(attempt, "manifest"), nil, upTo: limits.manifestBytes, timeout: .seconds(60))
    return try ArtifactManifest(untrusted: data, id: id, limits: limits)
  }

  /// Writes a file of the artifact and checks its size and digest while it arrives. After an error,
  /// nothing of it is left.
  func download(
    _ file: ArtifactManifest.File, of attempt: AttemptReference, to url: URL
  ) async throws {
    let path = url.path(percentEncoded: false)
    // Creates the file and fails if there is one, so that two paths cannot name the same file.
    let target = OpenFile(try FileDescriptor.create(path, isExecutable: file.isExecutable))
    do {
      // The coordinator is on the same PC, so this is slow only if something is wrong.
      let limit = Duration.seconds(60) + .seconds(Double(file.size) / 1_000_000)
      let result: Void? = try await withTimeout(limit) {
        try await receive(file, of: attempt, into: target)
      }
      if result == nil { throw Failure.unreachable("The file did not arrive in time") }
    } catch {
      unlink(path)
      throw error
    }
  }

  private final class OpenFile: Sendable {
    let descriptor: XcodeLinuxCloudFiles.FileDescriptor
    init(_ descriptor: consuming XcodeLinuxCloudFiles.FileDescriptor) {
      self.descriptor = descriptor
    }
  }

  private func receive(
    _ file: ArtifactManifest.File, of attempt: AttemptReference, into target: OpenFile
  ) async throws {
    let response = try await execute(
      .GET, path(attempt, "files/\(file.sha256)"), nil, timeout: .seconds(60))
    guard response.status == .ok else { throw try await failure(response) }
    var hash = SHA256()
    var size: Int64 = 0
    do {
      for try await part in response.body {
        size += Int64(part.readableBytes)
        guard size <= file.size else { throw Failure.damagedFile(file.path) }
        hash.update(data: part.readableBytesView)
        try target.descriptor.write(part.readableBytesView)
      }
    } catch let error as SystemError { throw error } catch let error as Failure {
      throw error
    } catch {
      try Task.checkCancellation()
      throw Failure.unreachable(String(describing: error))
    }
    guard size == file.size, ContentDigest(hash.finalize()) == file.sha256 else {
      throw Failure.damagedFile(file.path)
    }
  }

  // MARK: Reports

  func mayStart(_ attempt: AttemptReference) async throws -> Bool {
    let answer: StartAnswer = try await send(.POST, path(attempt, "start"), nil)
    return answer.mayStart
  }

  func conclude(_ attempt: AttemptReference, _ conclusion: JobConclusion) async throws {
    try await send(.PUT, path(attempt, "conclusion"), try APICoding.encode(conclusion))
  }

  func send(_ report: TestReport, of attempt: AttemptReference) async throws {
    try await send(.PUT, path(attempt, "report"), try APICoding.encode(report))
  }

  func send(log: Data, of attempt: AttemptReference) async throws {
    try await send(.PUT, path(attempt, "log"), log)
  }

  /// Says that nothing of the attempt is left. This is the last request about it.
  func end(_ attempt: AttemptReference) async throws { try await send(.POST, path(attempt, "end")) }

  // MARK: Requests

  private static let maximumAnswer = 1 << 20

  /// Never shut down, because it lasts as long as the process.
  private static let http: HTTPClient = {
    var configuration = HTTPClient.Configuration()
    configuration.redirectConfiguration = .disallow
    configuration.connectionPool.retryConnectionEstablishment = false
    return HTTPClient(
      eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton),
      configuration: configuration)
  }()

  private func path(_ attempt: AttemptReference, _ name: String) -> String {
    "/jobs/\(attempt.job)/attempts/\(attempt.number)/\(name)"
  }

  private func send(_ method: HTTPMethod, _ path: String, _ body: Data? = nil) async throws {
    _ = try await data(method, path, body, upTo: Self.maximumAnswer, timeout: .seconds(60))
  }

  private func send<Answer: Decodable>(
    _ method: HTTPMethod, _ path: String, _ body: Data?, timeout: TimeAmount = .seconds(30)
  ) async throws -> Answer {
    let data = try await data(method, path, body, upTo: Self.maximumAnswer, timeout: timeout)
    do { return try APICoding.decode(Answer.self, from: data) } catch { throw Failure.unexpected }
  }

  private func data(
    _ method: HTTPMethod, _ path: String, _ body: Data?, upTo size: Int, timeout: TimeAmount
  ) async throws -> Data {
    let response = try await execute(method, path, body, timeout: timeout)
    guard (200..<300).contains(response.status.code) else { throw try await failure(response) }
    return try await collect(response, upTo: size)
  }

  private func execute(
    _ method: HTTPMethod, _ path: String, _ body: Data?, timeout: TimeAmount
  ) async throws -> HTTPClientResponse {
    do {
      // Somebody else in this place could take the results, or give jobs of their own.
      let owner: uid_t
      do {
        owner = try FileDescriptor.owner(
          ofDirectory: directory, containingSocket: socket, othersMayEnter: true)
      } catch let error as SystemError where error.code == EPERM {
        throw Failure.untrusted("\(error)")
      }
      guard owner == self.owner else { throw Failure.untrusted("It belongs to another user") }
      let host = socket.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
      var request = HTTPClientRequest(url: "http+unix://\(host)/v1/sessions/\(session)\(path)")
      request.method = method
      request.headers.add(name: "Authorization", value: "Bearer \(token.text)")
      request.body = body.map { .bytes($0) }
      return try await Self.http.execute(request, timeout: timeout)
    } catch let failure as Failure { throw failure } catch {
      try Task.checkCancellation()
      throw Failure.unreachable(String(describing: error))
    }
  }

  private func collect(_ response: HTTPClientResponse, upTo size: Int) async throws -> Data {
    do {
      let body = try await withTimeout(.seconds(60)) {
        try await response.body.collect(upTo: size)
      }
      guard let body else { throw Failure.unreachable("The answer did not end in time") }
      return Data(body.readableBytesView)
    } catch let failure as Failure { throw failure } catch is NIOTooManyBytesError {
      throw Failure.unexpected
    } catch {
      try Task.checkCancellation()
      throw Failure.unreachable(String(describing: error))
    }
  }

  private func failure(_ response: HTTPClientResponse) async throws -> Failure {
    let data = try await collect(response, upTo: Self.maximumAnswer)
    guard let error = try? APICoding.decode(APIError.self, from: data) else { return .unexpected }
    return .refused(error)
  }
}
