import XcodeLinuxCloudCore

/// Slows down whoever keeps failing to prove who they are.
///
/// After too many failures, the answer waits and the connection ends after it. Otherwise one
/// connection could go on failing forever. A valid token never waits, so nobody can lock out a client
/// by failing from its address.
actor FailedAttempts {
  private struct Record {
    var count: Int
    let since: ContinuousClock.Instant
  }

  private let limits: CoordinatorServer.Configuration.Failures
  private var records: [AddressGroup: Record] = [:]

  init(_ limits: CoordinatorServer.Configuration.Failures) {
    self.limits = limits
  }

  /// Counts a failure, waits if there were too many, and returns the error to throw.
  func unauthorized(from group: AddressGroup) async -> any Error {
    let now = ContinuousClock.now
    records = records.filter { $0.value.since + limits.period > now }
    records[group, default: Record(count: 0, since: now)].count += 1
    if records[group]!.count > limits.free {
      // Without cancellation, because the connection has nothing else to do.
      try? await Task.sleep(for: limits.delay)
      return FinalAnswer(error: APIError(.unauthorized))
    }
    return APIError(.unauthorized)
  }
}
