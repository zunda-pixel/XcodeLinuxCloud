/// What a client asks for. It names typed parameters and never a command or a path.
public struct JobRequest: Hashable, Sendable, Codable {
  public var work: Work
  public var hostRequirements: [CapabilityKey: CapabilityRequirement]
  public var limits: RequestedTimeLimits

  public enum Work: Hashable, Sendable, Codable {
    /// Runs the tests in an artifact of kind ``ArtifactManifest/Kind/iOSDeviceTests`` on a device.
    case iOSDeviceTests(
      artifact: ContentDigest, deviceRequirements: [CapabilityKey: CapabilityRequirement])

    func canEnd(as outcome: JobOutcome) -> Bool {
      switch self {
      case .iOSDeviceTests: outcome != .buildFailed
      }
    }
  }

  public init(
    work: Work, hostRequirements: [CapabilityKey: CapabilityRequirement] = [:],
    limits: RequestedTimeLimits = RequestedTimeLimits()
  ) {
    self.work = work
    self.hostRequirements = hostRequirements
    self.limits = limits
  }

  /// Returns where the job can run, or `nil` if the runner cannot take it now.
  public func placement(on runner: RunnerCapabilities) -> JobPlacement? {
    guard hostRequirements.areSatisfied(by: runner.host) else { return nil }
    switch work {
    case .iOSDeviceTests(_, let deviceRequirements):
      let device = runner.devices.first { device in
        device.capabilities.availability == .available
          && deviceRequirements.areSatisfied(by: device.capabilities.values)
      }
      return device.map { .device($0.id) }
    }
  }
}

/// The part of a runner that a job occupies.
public enum JobPlacement: Hashable, Sendable, Codable {
  case device(DeviceID)
}

/// The limits that the owner of the system set, in seconds.
public struct TimeLimits: Hashable, Sendable, Codable {
  public var queue: Int
  public var preparation: Int
  public var run: Int
  public var cleanup: Int

  public init(queue: Int, preparation: Int, run: Int, cleanup: Int) {
    self.queue = queue
    self.preparation = preparation
    self.run = run
    self.cleanup = cleanup
  }

  /// The most that any job gets (ADR-0009).
  public static let maximum = TimeLimits(
    queue: 24 * 60 * 60, preparation: 5 * 60, run: 60 * 60, cleanup: 2 * 60)

  /// These limits, but none above the maximum. A runner does not trust what it receives.
  public var withinMaximum: TimeLimits {
    func limit(_ value: KeyPath<TimeLimits, Int>) -> Int {
      min(Self.maximum[keyPath: value], max(0, self[keyPath: value]))
    }
    return TimeLimits(
      queue: limit(\.queue), preparation: limit(\.preparation), run: limit(\.run),
      cleanup: limit(\.cleanup))
  }

  /// Applies the wishes of a job. A job can shorten a limit but never extend it.
  public func shortened(by request: RequestedTimeLimits) -> TimeLimits {
    func limit(_ maximum: Int, _ requested: Int?) -> Int {
      min(maximum, max(0, requested ?? maximum))
    }
    return TimeLimits(
      queue: limit(queue, request.queue), preparation: limit(preparation, request.preparation),
      run: limit(run, request.run), cleanup: cleanup)
  }
}

/// The limits that a job asks for, in seconds. `nil` accepts the maximum.
///
/// A job has no say in cleanup, because cleanup protects the device and the next job.
public struct RequestedTimeLimits: Hashable, Sendable, Codable {
  public var queue: Int?
  public var preparation: Int?
  public var run: Int?

  public init(queue: Int? = nil, preparation: Int? = nil, run: Int? = nil) {
    self.queue = queue
    self.preparation = preparation
    self.run = run
  }
}
