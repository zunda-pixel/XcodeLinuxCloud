/// Runs the operation and cancels it when the time is over. Returns `nil` in that case.
package func withTimeout<Result: Sendable>(
  _ timeout: Duration, _ operation: @escaping @Sendable () async throws -> Result
) async throws -> Result? {
  try await withThrowingTaskGroup(of: Result?.self) { group in
    group.addTask { try await operation() }
    group.addTask {
      try await Task.sleep(for: timeout)
      return nil
    }
    defer { group.cancelAll() }
    return try await group.next() ?? nil
  }
}
