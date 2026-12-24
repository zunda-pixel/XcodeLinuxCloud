import XcodeLinuxCloudCore

/// Limits how many bodies the coordinator collects in memory at the same time for one client.
///
/// The store counts uploads of files, but it sees a manifest or a job only when it is complete.
actor BodySlots {
  private let limit: Int
  private var used: [ClientID: Int] = [:]

  init(perClient limit: Int) {
    self.limit = limit
  }

  func use<Result: Sendable>(
    by client: ClientID, _ body: @Sendable () async throws -> Result
  ) async throws -> Result {
    let count = used[client, default: 0]
    guard count < limit else { throw APIError(.limitReached, limit: .uploads) }
    used[client] = count + 1
    defer { used[client] = used[client].flatMap { $0 > 1 ? $0 - 1 : nil } }
    return try await body()
  }
}
