import Foundation
import Logging
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// Takes jobs from the coordinator and runs them on the connected iPhones (ADR-0009).
public actor Runner {
  public struct Configuration: Sendable {
    /// A copy of go-ios from ``GoIOS/verifiedCopy(of:in:)``.
    public var program: URL
    /// A private directory that exists. Everything of an earlier process in it has to be gone.
    public var directory: URL
    public var leases: DeviceLeases
    /// How long to wait after a problem before the next attempt.
    var pause = Duration.seconds(2)
    /// How long to wait before the next attempt to clean up an iPhone.
    var recoveryPause = Duration.seconds(60)
    var recoveryLimit = Duration.seconds(60)
    var settlingTime = Duration.seconds(10)
    var patienceAtEnd = Duration.seconds(15)
    var reportPause = Duration.seconds(1)

    public init(program: URL, directory: URL, leases: DeviceLeases) {
      self.program = program
      self.directory = directory
      self.leases = leases
    }
  }

  public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
    /// Two processes with one token would take the jobs from each other.
    case replaced
    case refused(APIError.Code)

    public var description: String {
      switch self {
      case .replaced: "Another runner uses the same token. Only one of them can run."
      case .refused(let code):
        "The coordinator does not accept this runner (\(code.rawValue)). Check the token."
      }
    }
  }

  private struct Device {
    let id = DeviceID()
    /// For a port of its own.
    let number: UInt16
    var capabilities = DeviceCapabilities(
      availability: .unavailable(reason: "Not checked"), values: [:])
    var activity: Activity?
    var nextRecovery = ContinuousClock.now
  }

  private enum Activity {
    case job(AttemptReference)
    case recovery
  }

  private struct Job {
    let execution: JobExecution
    let task: Task<Void, Never>
    var isStopping = false
  }

  private let connection: RunnerConnection
  private let configuration: Configuration
  private let logger: Logger
  private var devices: [String: Device] = [:]
  private var jobs: [AttemptReference: Job] = [:]
  private var recoveries: [String: Task<Void, Never>] = [:]
  private var question: Task<RunnerInstructions, any Error>?

  public init(connection: RunnerConnection, configuration: Configuration, logger: Logger) {
    self.connection = connection
    self.configuration = configuration
    self.logger = logger
  }

  /// Works until the task is cancelled. Returns only after every iPhone is cleaned up.
  public func run() async throws {
    do {
      try FileManager.default.createDirectory(
        at: idleDirectory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try await greet()
      while !Task.isCancelled { try await step() }
    } catch is CancellationError {
      // The normal end.
    } catch {
      await stopEverything(error as? Failure == .replaced ? .abandoned : .shutdown)
      throw error
    }
    await stopEverything(.shutdown)
  }

  /// For the commands that look at the iPhones. The files of a job do not count for their limit.
  private var idleDirectory: URL { configuration.directory.appending(path: "devices") }

  private func stopEverything(_ reason: JobExecution.StopReason) async {
    for attempt in jobs.keys { stop(attempt, reason) }
    for recovery in recoveries.values { recovery.cancel() }
    // In a task of its own, because this one is cancelled.
    let tasks = jobs.values.map(\.task) + recoveries.values
    await Task { for task in tasks { await task.value } }.value
  }

  // MARK: Coordinator

  private func greet() async throws {
    var isFirst = true
    while true {
      do {
        try await connection.begin(active: Array(jobs.keys))
        logger.info("Connected to the coordinator")
        return
      } catch let failure as RunnerConnection.Failure where failure.isTemporary {
        if isFirst {
          logger.warning("Waiting for the coordinator", metadata: ["error": "\(failure)"])
        }
        isFirst = false
        try await Task.sleep(for: configuration.pause)
      } catch RunnerConnection.Failure.refused(let error) { throw Failure.refused(error.code) }
    }
  }

  private func step() async throws {
    await refreshDevices()
    // Otherwise a job could still come, although this process ends.
    try Task.checkCancellation()
    let poll = RunnerPoll(
      capabilities: capabilities,
      active: jobs.map { .init($0.key, isStopping: $0.value.isStopping) })
    let question = Task { [connection] in try await connection.instructions(poll) }
    self.question = question
    defer { self.question = nil }
    do {
      let instructions = try await withTaskCancellationHandler {
        try await question.value
      } onCancel: {
        question.cancel()
      }
      if !follow(instructions) {
        // The coordinator learns about the device with the next question.
        try await Task.sleep(for: configuration.pause)
      }
    } catch let failure as RunnerConnection.Failure {
      switch failure {
      case .refused(let error) where error.code == .unknownSession: try await greet()
      case .refused(let error) where error.code == .replacedSession: throw Failure.replaced
      case .refused(let error) where [.unauthorized, .forbidden].contains(error.code):
        throw Failure.refused(error.code)
      case .untrusted: throw failure
      default:
        logger.warning("The coordinator gave no instructions", metadata: ["error": "\(failure)"])
        try await Task.sleep(for: configuration.pause)
      }
    } catch is CancellationError {
      // Something has changed here, so the question has to be asked again. If it was this task that was
      // cancelled, the loop ends.
      try Task.checkCancellation()
    }
  }

  /// Returns `false` if a job could not start.
  private func follow(_ instructions: RunnerInstructions) -> Bool {
    for attempt in instructions.cancelled { stop(attempt, .cancelled) }
    for attempt in instructions.abandoned { stop(attempt, .abandoned) }
    return instructions.assignment.map(start) ?? true
  }

  /// The coordinator learns about a change at once. Without an open question, the next one tells it.
  private func change() {
    question?.cancel()
  }

  private var capabilities: RunnerCapabilities {
    var host: [CapabilityKey: CapabilityValue] = [:]
    #if os(Linux)
      host[.os] = .text("linux")
    #endif
    #if arch(x86_64)
      host[.architecture] = .text("x86_64")
    #elseif arch(arm64)
      host[.architecture] = .text("arm64")
    #endif
    host[.goIOS] = Version("1.3.2").map { .version($0) }
    return RunnerCapabilities(
      host: host, devices: devices.values.map { .init(id: $0.id, capabilities: $0.capabilities) })
  }

  // MARK: Jobs

  private func start(_ assignment: RunnerInstructions.Assignment) -> Bool {
    let attempt = assignment.attempt
    // The answer to an older question can contain it again.
    guard jobs[attempt] == nil else { return true }
    guard case .device(let id) = assignment.placement,
      let udid = devices.first(where: { $0.value.id == id })?.key, let device = devices[udid],
      device.activity == nil, device.capabilities.availability == .available
    else {
      // The job goes back to the queue, because this runner does not list it.
      logger.warning("Cannot take a job", metadata: ["job": "\(attempt.job)"])
      return false
    }
    logger.info("Took a job", metadata: ["job": "\(attempt.job)", "attempt": "\(attempt.number)"])
    devices[udid]?.activity = .job(attempt)
    devices[udid]?.capabilities.availability = .leased
    var execution = JobExecution(
      assignment: assignment, connection: connection, program: configuration.program, udid: udid,
      agentPort: port(of: device), leases: configuration.leases,
      // "services/xlc-service" finds a running job by this name.
      directory: configuration.directory.appending(path: "job-\(attempt.job)-\(attempt.number)"),
      logger: logger)
    execution.settlingTime = configuration.settlingTime
    execution.patienceAtEnd = configuration.patienceAtEnd
    execution.pause = configuration.reportPause
    let task = Task { [execution] in
      let problem = await execution.run()
      finish(attempt, on: udid, problem)
    }
    jobs[attempt] = Job(execution: execution, task: task)
    return true
  }

  private func finish(_ attempt: AttemptReference, on udid: String, _ problem: String?) {
    jobs[attempt] = nil
    devices[udid]?.activity = nil
    if let problem {
      logger.error("An iPhone needs attention", metadata: ["reason": "\(problem)"])
      devices[udid]?.capabilities.availability = .unavailable(reason: problem)
      devices[udid]?.nextRecovery = .now + configuration.recoveryPause
    }
    change()
  }

  private func stop(_ attempt: AttemptReference, _ reason: JobExecution.StopReason) {
    guard let job = jobs[attempt] else { return }
    // Also if it stops already, because the end of this process leaves less time for the reports.
    job.execution.stop(reason)
    guard !job.isStopping else { return }
    logger.info("Stopping a job", metadata: ["job": "\(attempt.job)", "reason": "\(reason)"])
    jobs[attempt]?.isStopping = true
    job.task.cancel()
  }

  // MARK: Devices

  /// go-ios takes the next ports for its own use.
  private func port(of device: Device) -> UInt16 { 28100 + device.number * 100 }

  private func refreshDevices() async {
    let connected: [String]
    do {
      connected = try await GoIOS.devices(
        executable: configuration.program, directory: idleDirectory)
    } catch {
      if Task.isCancelled { return }
      logger.warning("The iPhones could not be listed", metadata: ["error": "\(error)"])
      // They may still be there, so they keep their names.
      for udid in devices.keys where devices[udid]?.activity == nil {
        devices[udid]?.capabilities.availability = .unavailable(reason: "usbmuxd does not answer")
      }
      return
    }
    for udid in devices.keys where !connected.contains(udid) && devices[udid]?.activity == nil {
      logger.info("An iPhone is gone", metadata: ["device": "\(devices[udid]!.id)"])
      devices[udid] = nil
    }
    for udid in connected {
      if devices[udid] == nil {
        let used = Set(devices.values.map(\.number))
        devices[udid] = Device(number: (0..<100).first { !used.contains($0) } ?? 0)
        logger.info("Found an iPhone", metadata: ["device": "\(devices[udid]!.id)"])
      }
      guard devices[udid]?.activity == nil else { continue }
      let capabilities = await check(udid)
      // Then the check was interrupted and says nothing.
      if Task.isCancelled { return }
      // A job cannot have started in the meantime, because only the answer to a question does that.
      if devices[udid]?.capabilities.availability != capabilities.availability {
        logger.info(
          "The state of an iPhone changed",
          metadata: [
            "device": "\(devices[udid]!.id)", "state": "\(capabilities.availability)",
          ])
      }
      devices[udid]?.capabilities = capabilities
    }
  }

  private func check(_ udid: String) async -> DeviceCapabilities {
    let goIOS = GoIOS(
      executable: configuration.program, udid: udid, directory: idleDirectory)
    var result = DeviceCapabilities(availability: .available, values: [:])
    func unavailable(_ reason: String) -> DeviceCapabilities {
      result.availability = .unavailable(reason: reason)
      return result
    }
    do {
      let info = try await goIOS.info(timeout: .seconds(10))
      result.values[.model] = .text(info.model)
      result.values[.iOSVersion] = Version(info.version).map { .version($0) }
      if try configuration.leases.lease(of: udid) != nil {
        recover(udid)
        return unavailable("Something of an earlier job is still on the iPhone")
      }
      if info.isLocked { return unavailable("The iPhone is locked") }
      guard try await goIOS.hasDeveloperImage(timeout: .seconds(10)) else {
        return unavailable("The developer disk image is not mounted")
      }
      return result
    } catch { return unavailable(DeviceTestRun.describe(error)) }
  }

  /// Cleans up in the background, because the coordinator must not wait for it.
  private func recover(_ udid: String) {
    guard let device = devices[udid], device.nextRecovery <= .now else { return }
    devices[udid]?.activity = .recovery
    recoveries[udid] = Task { [configuration, logger] in
      let directory = configuration.directory.appending(path: "recovery-\(device.id)")
      var problem: String?
      do {
        try FileManager.default.createDirectory(
          at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TunnelAgent(
          executable: configuration.program, udid: udid, directory: directory,
          port: port(of: device))
        problem = try await agent.withTunnel {
          try await DeviceTestRun.recover(
            agent.goIOS, leases: configuration.leases, limit: configuration.recoveryLimit,
            settlingTime: configuration.settlingTime
          ) { bundles in
            logger.warning(
              "Removing the apps of an earlier job",
              metadata: ["apps": "\(bundles.map(\.string).joined(separator: ", "))"])
          }
        }
      } catch { problem = DeviceTestRun.describe(error) }
      if let problem {
        logger.error("An iPhone could not be cleaned up", metadata: ["reason": "\(problem)"])
      }
      finishRecovery(of: udid)
    }
  }

  private func finishRecovery(of udid: String) {
    recoveries[udid] = nil
    devices[udid]?.activity = nil
    devices[udid]?.nextRecovery = .now + configuration.recoveryPause
    change()
  }
}

extension CapabilityKey {
  static let os = CapabilityKey("os")!
  static let architecture = CapabilityKey("arch")!
  static let goIOS = CapabilityKey("tool.go-ios")!
  static let model = CapabilityKey("device.model")!
  static let iOSVersion = CapabilityKey("ios.version")!
}
