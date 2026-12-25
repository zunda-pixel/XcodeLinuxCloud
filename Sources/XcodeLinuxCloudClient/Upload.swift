import AsyncHTTPClient
import Foundation
import NIOCore
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// What an upload is about to send. Files that the coordinator has already are not part of it.
public struct UploadPart: Hashable, Sendable {
  public let files: Int
  public let bytes: Int64
}

extension CoordinatorConnection {
  /// The coordinator allows four for one client. This leaves one for another command.
  private static let uploadsAtOnce = 3
  /// The coordinator measures the speed of every file. Large ones that share a slow network could
  /// all be too slow, so they travel alone.
  private static let largeFile: Int64 = 1 << 20

  /// Sends everything that the coordinator does not have yet, and returns the ID of the artifact.
  ///
  /// After an interruption, the next call continues with the missing files.
  ///
  /// - Parameter onPart: Hears about every group of files before it is sent.
  public func upload(
    _ products: Products, token: Secret, onPart: (UploadPart) -> Void
  ) async throws -> ContentDigest {
    let (manifest, id) = try products.manifest.encoded()
    guard manifest.count <= ArtifactManifest.Limits.standard.manifestBytes else {
      throw ProductsProblem.contents(.manifestTooLarge)
    }
    // Several files can have the same content.
    let files = Dictionary(products.manifest.files.map { ($0.sha256, $0) }) { first, _ in first }
    var sent: Set<ContentDigest> = []
    while let missing = try await offer(manifest, id: id, token: token) {
      let part = Set(missing).compactMap { files[$0] }
      // Without this check, a coordinator could keep the client busy forever, or make it send one
      // file many times.
      guard !part.isEmpty, part.count == missing.count, sent.isDisjoint(with: missing) else {
        throw ClientFailure.unexpectedAnswer
      }
      onPart(UploadPart(files: part.count, bytes: part.reduce(0) { $0 + $1.size }))
      try await withThrowingTaskGroup(of: Void.self) { group in
        for (index, file) in part.filter({ $0.size < Self.largeFile }).enumerated() {
          if index >= Self.uploadsAtOnce { try await group.next() }
          group.addTask { try await send(file, from: products, token: token) }
        }
        try await group.waitForAll()
      }
      for file in part where file.size >= Self.largeFile {
        try await send(file, from: products, token: token)
      }
      sent.formUnion(missing)
    }
    return id
  }

  /// Repeats the operation while other commands of this machine use all places for uploads.
  private func waitingForPlace<Result: Sendable>(
    _ operation: () async throws -> Result
  ) async throws -> Result {
    let end = ContinuousClock.now + limits.otherUploads
    while true {
      do { return try await operation() } catch ClientFailure.refused(let error)
        where error.limit == .uploads && ContinuousClock.now < end
      { try await Task.sleep(for: limits.pauseBetweenAttempts) }
    }
  }

  /// Returns the files that the coordinator needs first, or `nil` if it accepted the manifest.
  private func offer(
    _ manifest: Data, id: ContentDigest, token: Secret
  ) async throws -> [ContentDigest]? {
    try await waitingForPlace {
      let response = try await execute(
        .PUT, "v1/artifacts/\(id)", token: token, body: .bytes(manifest),
        timeout: Self.uploadTime(for: Int64(manifest.count)))
      if (200..<300).contains(response.status.code) { return nil }
      let error = try await error(response)
      guard error.code == .missingFiles, let missing = error.missingFiles else {
        throw ClientFailure.refused(error)
      }
      return missing
    }
  }

  private func send(
    _ file: ArtifactManifest.File, from products: Products, token: Secret
  ) async throws {
    try await waitingForPlace {
      // Again for every attempt, because an attempt reads the file.
      let content = try FileContent(of: file.path, in: products)
      let response: HTTPClientResponse
      do {
        response = try await execute(
          .PUT, "v1/files/\(file.sha256)", token: token,
          body: .stream(content, length: .known(file.size)),
          timeout: Self.uploadTime(for: file.size))
      } catch {
        if content.hasOtherSize(than: file.size) { throw ProductsProblem.changed(file.path) }
        throw error
      }
      if (200..<300).contains(response.status.code) { return }
      let error = try await error(response)
      switch error.code {
      case .digestMismatch, .sizeMismatch: throw ProductsProblem.changed(file.path)
      default: throw ClientFailure.refused(error)
      }
    }
  }

  /// A little more than the coordinator allows, so that its answer arrives.
  private static func uploadTime(for size: Int64) -> TimeAmount {
    .seconds(60 + size / 1_000_000)
  }

  /// Submits a job. This must not be repeated, because the coordinator would run the tests twice.
  public func submit(_ request: JobRequest, token: Secret) async throws -> JobStatus {
    let body = try APICoding.encode(request)
    // The coordinator refuses a request without a place before it reads the job.
    return try await waitingForPlace {
      let response = try await execute(.POST, "v1/jobs", token: token, body: .bytes(body))
      guard (200..<300).contains(response.status.code) else {
        throw ClientFailure.refused(try await error(response))
      }
      return try await answer(JobStatus.self, of: response)
    }
  }
}

/// The content of a file in parts, so that a large one does not fill the memory.
private struct FileContent: AsyncSequence, Sendable {
  typealias Element = ByteBuffer

  private final class OpenFile: Sendable {
    // A module that NIO exports has a type of the same name.
    let descriptor: XcodeLinuxCloudFiles.FileDescriptor

    let path: RelativePath

    init(_ path: RelativePath, in products: Products) throws {
      self.path = path
      do {
        descriptor = try XcodeLinuxCloudFiles.FileDescriptor.openForReading(
          products.localPath(of: path))
      } catch let error as SystemError where error.code == ENOENT {
        // Probably another build, or somebody cleaned the products.
        throw ProductsProblem.changed(path)
      } catch { throw ProductsProblem.unreadable(path, reason: "\(error)") }
    }
  }

  private let file: OpenFile

  init(of path: RelativePath, in products: Products) throws {
    file = try OpenFile(path, in: products)
  }

  func hasOtherSize(than size: Int64) -> Bool {
    (try? file.descriptor.status().st_size).map { Int64($0) != size } ?? false
  }

  struct AsyncIterator: AsyncIteratorProtocol {
    private let file: OpenFile

    fileprivate init(_ content: FileContent) { file = content.file }

    mutating func next() async throws -> ByteBuffer? {
      let part: [UInt8]
      do { part = try file.descriptor.read(upTo: 1 << 18) } catch {
        throw ProductsProblem.unreadable(file.path, reason: "\(error)")
      }
      return part.isEmpty ? nil : ByteBuffer(bytes: part)
    }
  }

  /// Call this only once, because the iterators share the position in the file.
  func makeAsyncIterator() -> AsyncIterator { AsyncIterator(self) }
}
