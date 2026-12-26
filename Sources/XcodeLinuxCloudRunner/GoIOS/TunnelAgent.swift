import Foundation

/// The process of go-ios that connects to an iPhone over a network of its own.
///
/// Every program that can reach its ports can control the iPhone, because they ask for no password.
/// Start it only where ``NetworkIsolation`` finds nothing but loopback.
public struct TunnelAgent: Sendable {
  let goIOS: GoIOS
  let port: UInt16
  private let process: ChildProcess
  private let directory: URL

  /// - Parameter directory: A private directory of its own. go-ios keeps the key of the tunnel here.
  public init(executable: URL, udid: String, directory: URL, port: UInt16 = 28100) {
    goIOS = GoIOS(executable: executable, udid: udid, directory: directory, agentPort: port)
    self.port = port
    self.directory = directory
    process = ChildProcess(
      executable: executable, environment: GoIOS.environment(udid: udid, directory: directory),
      directory: directory, maximumBytes: 64 << 20)
  }

  /// Runs the operation while the tunnel is up, and ends the agent afterwards.
  public func withTunnel<Result: Sendable>(
    timeout: Duration = .seconds(30), _ operation: @Sendable () async throws -> Result
  ) async throws -> Result {
    let state = AgentState()
    let agent = Task {
      // `tunnel stopagent` ignores the port (issue #45), so only a signal ends the agent.
      let ending: Swift.Result<ProcessEnding, any Error>
      do {
        ending = .success(
          try await process.run(
            [
              "tunnel", "start", "--userspace", "--tunnel-info-port=\(port)",
              "--pair-record-path=\(directory.path(percentEncoded: false))",
            ],
            output: directory.appending(path: "agent.out"),
            log: directory.appending(path: "agent.log"), timeout: .seconds(365 * 24 * 60 * 60)))
      } catch { ending = .failure(error) }
      await state.end(ending)
    }
    do {
      try await waitUntilReady(state, ContinuousClock.now + timeout)
      let result = try await operation()
      await end(agent)
      return result
    } catch {
      await end(agent)
      throw error
    }
  }

  private func reason(for ending: ProcessEnding) -> String {
    let log = (try? Data(contentsOf: directory.appending(path: "agent.log"))) ?? Data()
    let reason = GoIOS.reason(in: log, udid: goIOS.udid)
    return reason.isEmpty ? " (\(ending))" : reason
  }

  private func end(_ agent: Task<Void, Never>) async {
    agent.cancel()
    await agent.value
  }

  private actor AgentState {
    private(set) var ending: Swift.Result<ProcessEnding, any Error>?
    func end(_ ending: Swift.Result<ProcessEnding, any Error>) { self.ending = ending }
  }

  private func waitUntilReady(
    _ state: AgentState, _ deadline: ContinuousClock.Instant
  ) async throws {
    while ContinuousClock.now < deadline {
      if let ending = try await state.ending?.get() {
        throw GoIOS.Problem.failed("The tunnel to the iPhone ended at once\(reason(for: ending))")
      }
      // An error means that the agent does not answer yet.
      let tunnel = try? await goIOS.tunnel(timeout: .seconds(5))
      try Task.checkCancellation()
      if tunnel != nil { return }
      try await Task.sleep(for: .milliseconds(300))
    }
    throw GoIOS.Problem.failed("The tunnel to the iPhone did not start in time")
  }
}
