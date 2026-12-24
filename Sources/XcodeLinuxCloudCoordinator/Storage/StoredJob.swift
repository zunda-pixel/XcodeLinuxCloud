import Foundation
import XcodeLinuxCloudCore

/// A job together with what only the coordinator needs to know about it.
public struct StoredJob: Hashable, Sendable, Codable {
  public internal(set) var job: Job
  /// The client that submitted the job. No other client may learn that it exists.
  public let client: ClientID
  public let submittedAt: Date
  public internal(set) var finishedAt: Date?

  /// The artifact that must stay on disk while the job can still need it.
  var artifactInUse: ArtifactKey? {
    if case .finished = job.state { return nil }
    switch job.request.work {
    case .iOSDeviceTests(let artifact, _): return ArtifactKey(client: client, id: artifact)
    }
  }
}

/// Names an artifact. The digest alone is not enough, because clients do not share artifacts.
public struct ArtifactKey: Hashable, Sendable {
  public let client: ClientID
  public let id: ContentDigest

  public init(client: ClientID, id: ContentDigest) {
    self.client = client
    self.id = id
  }
}
