import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// Installs the apps of an artifact on one iPhone, runs their tests, and removes the apps
/// (ADR-0005).
///
/// Never run two of them on the same iPhone.
public struct DeviceTestRun: Sendable {
  public struct Result: Sendable {
    public let conclusion: JobConclusion
    public let report: TestReport
    /// Why the iPhone cannot take another job, or `nil` if nothing of this one is left on it.
    public let deviceProblem: String?
  }

  let goIOS: GoIOS
  /// The directory with the files that the manifest lists. Their digests have to be checked already.
  let artifact: URL
  let manifest: ArtifactManifest
  /// A private and empty directory for this run, which must not be the one of ``goIOS``.
  let directory: URL
  let leases: DeviceLeases
  let limits: TimeLimits
  /// How long to wait before asking whether the iPhone survived. The agent needs a moment to notice.
  var pauseAfterLoss = Duration.seconds(3)

  public init(
    goIOS: GoIOS, artifact: URL, manifest: ArtifactManifest, directory: URL, leases: DeviceLeases,
    limits: TimeLimits
  ) {
    self.goIOS = goIOS
    self.artifact = artifact
    self.manifest = manifest
    self.directory = directory
    self.leases = leases
    self.limits = limits
  }

  /// What the tests printed. The file is missing if no test started.
  public var testLog: URL { directory.appending(path: "tests.log") }

  /// - Parameters:
  ///   - confirmStart: Asks whether the job may change the iPhone. After `false`, nothing happens.
  ///   - onConclusion: Hears how the job ended before the apps are removed. Nothing changes that
  ///     afterwards.
  /// - Returns: The result, also after a cancellation. The iPhone is clean by then, or
  ///   ``Result/deviceProblem`` says why not.
  public func run(
    confirmStart: @Sendable () async throws -> Bool = { true },
    onConclusion: @Sendable (JobConclusion) async -> Void = { _ in }
  ) async -> Result {
    let empty = TestReport(cases: [])
    let plan: Plan
    do {
      plan = try await prepare(Deadline(limits.preparation))
      guard try await confirmStart() else { throw CancellationError() }
      try leases.take(.init(bundles: manifest.bundles.map(\.bundleIdentifier)), of: goIOS.udid)
    } catch {
      let conclusion = Self.conclusion(for: Task.isCancelled ? CancellationError() : error)
      await onConclusion(conclusion)
      return Result(conclusion: conclusion, report: empty, deviceProblem: nil)
    }

    var report = empty
    let conclusion: JobConclusion
    do {
      let deadline = Deadline(limits.run)
      try await install(plan, deadline)
      (conclusion, report) = try await test(plan, deadline)
    } catch {
      // Ctrl-C in a terminal can also reach go-ios itself.
      conclusion = Self.conclusion(for: Task.isCancelled ? CancellationError() : error)
    }
    await onConclusion(conclusion)
    // In a task of its own, because a cancelled job must be cleaned up too.
    let problem = await Task { await cleanUp(plan) }.value
    return Result(conclusion: conclusion, report: report, deviceProblem: problem)
  }

  /// Removes what an earlier run of this program left on the iPhone. Call this before the first job.
  ///
  /// - Returns: Why the iPhone cannot take a job, or `nil`.
  public static func recover(
    _ goIOS: GoIOS, leases: DeviceLeases, limit: Duration = .seconds(60)
  ) async -> String? {
    do {
      guard let lease = try leases.lease(of: goIOS.udid) else { return nil }
      try await remove(lease.bundles, from: goIOS, Deadline(limit))
      try leases.release(goIOS.udid)
      return nil
    } catch { return "The apps of an earlier job could not be removed: \(describe(error))" }
  }

  // MARK: Steps

  private struct Plan {
    let apps: [ArtifactManifest.AppNames]
    /// The names of the programs in the apps. Their processes must be gone in the end.
    let executables: Set<String>
    let settings: XCTestRunFile
    let uiTargetAppName: String?
    let installedBefore: Set<String>
    let processesBefore: Set<Int>
  }

  /// Changes nothing on the iPhone.
  private func prepare(_ deadline: Deadline) async throws -> Plan {
    let settings = try XCTestRunFile(read(manifest.xctestrun), in: manifest)
    let testBundle = artifact.appending(path: try settings.testBundlePath.string)
    guard try !SwiftTesting.isUsed(byTestBundle: testBundle.path(percentEncoded: false)) else {
      throw Refusal("The tests use Swift Testing, so go-ios would leave some of them out")
    }
    var apps: [ArtifactManifest.AppNames] = []
    var executables: Set<String> = []
    var uiTargetAppName: String?
    for bundle in manifest.bundles {
      let infoPlist = try read(bundle.path.appending("Info.plist"))
      let names = try manifest.appNames(infoPlist: infoPlist, of: bundle)
      if let name = names.bundleName, apps.contains(where: { $0.bundleName == name }) {
        throw Refusal("Two apps of the job have the name \(name.neutralizedForTerminal)")
      }
      if bundle.path == settings.uiTargetAppPath { uiTargetAppName = names.bundleName }
      let content = try? PropertyListValue(untrusted: infoPlist).dictionary
      if let executable = content?["CFBundleExecutable"]?.string { executables.insert(executable) }
      apps.append(names)
    }

    // go-ios would only say that it got no process ID.
    guard try await !goIOS.isLocked(timeout: try deadline.remaining()) else {
      throw Refusal("The iPhone is locked. Unlock it, and keep it from locking itself")
    }
    let installed = try await goIOS.apps(timeout: try deadline.remaining())
    for app in installed {
      guard let conflict = apps.first(where: { $0.conflicts(with: app) }) else { continue }
      // go-ios could test the wrong app, and the installed one may hold data of the owner.
      throw Refusal(
        """
        The app \(conflict.bundleIdentifier) of the job is already on the iPhone, or another one has \
        its name. Remove it first
        """)
    }
    let processes = try await goIOS.processes(timeout: try deadline.remaining())
    return Plan(
      apps: apps, executables: executables, settings: settings, uiTargetAppName: uiTargetAppName,
      installedBefore: Set(installed.map(\.identifier)), processesBefore: Set(processes.map(\.id)))
  }

  private func install(_ plan: Plan, _ deadline: Deadline) async throws {
    for bundle in manifest.bundles {
      let path = artifact.appending(path: bundle.path.string, directoryHint: .isDirectory)
      try await goIOS.install(path, timeout: try deadline.remaining())
    }
    let new = try await goIOS.apps(timeout: try deadline.remaining())
      .filter { !plan.installedBefore.contains($0.identifier) }
    let expected = Set(plan.apps.map(\.bundleIdentifier.string))
    guard Set(new.map(\.identifier)) == expected, new.count == expected.count,
      plan.apps.allSatisfy({ app in
        app.bundleName == nil
          || new.contains {
            $0.identifier == app.bundleIdentifier.string && $0.name == app.bundleName
          }
      })
    else { throw Refusal("Other apps than expected are on the iPhone after the installation") }
  }

  private func test(
    _ plan: Plan, _ deadline: Deadline
  ) async throws -> (JobConclusion, TestReport) {
    let file = directory.appending(path: "job.xctestrun")
    try FileDescriptor.create(file.path(percentEncoded: false))
      .write(try plan.settings.contentForGoIOS(uiTargetAppName: plan.uiTargetAppName))
    guard let tunnel = try await goIOS.tunnel(timeout: try deadline.remaining()) else {
      throw Refusal("There is no tunnel to the iPhone")
    }
    let reading = try await goIOS.runTests(
      file, in: directory, testLog: testLog, timeout: try deadline.remaining()
    ).read()
    var staysConnected = true
    if case .interrupted = reading {
      try await Task.sleep(for: pauseAfterLoss)
      staysConnected = await isConnected(through: tunnel)
    }
    return reading.conclusion(staysConnected: staysConnected)
  }

  private func isConnected(through tunnel: GoIOS.Tunnel) async -> Bool {
    // The agent can keep listing a dead tunnel (issue #47), so the iPhone has to answer as well.
    guard (try? await goIOS.processes(timeout: .seconds(10))) != nil else { return false }
    return (try? await goIOS.tunnel(timeout: .seconds(10))) == tunnel
  }

  private func cleanUp(_ plan: Plan) async -> String? {
    let deadline = Deadline(limits.cleanup)
    do {
      try await Self.remove(plan.apps.map(\.bundleIdentifier), from: goIOS, deadline)
      try await deadline.retry {
        let left = try await goIOS.processes(timeout: try deadline.remaining())
          .contains { plan.executables.contains($0.name) && !plan.processesBefore.contains($0.id) }
        if left { throw Refusal("A program of the job is still running") }
      }
      try leases.release(goIOS.udid)
      return nil
    } catch { return "The iPhone could not be cleaned up: \(Self.describe(error))" }
  }

  /// `uninstall` reports success also for a missing app, so only the list shows what happened.
  private static func remove(
    _ bundles: [BundleIdentifier], from goIOS: GoIOS, _ deadline: Deadline
  ) async throws {
    try await deadline.retry {
      let installed = Set(
        try await goIOS.apps(timeout: try deadline.remaining()).map(\.identifier))
      let left = bundles.filter { installed.contains($0.string) }
      guard !left.isEmpty else { return }
      for bundle in left { try await goIOS.uninstall(bundle, timeout: try deadline.remaining()) }
      throw Refusal("An app of the job is still on the iPhone")
    }
  }

  // MARK: Helpers

  /// A problem that this program found, with an explanation for the user.
  private struct Refusal: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
  }

  private func read(_ path: RelativePath) throws -> Data {
    let file = try FileDescriptor.openForReading(
      artifact.appending(path: path.string, directoryHint: .notDirectory).path(
        percentEncoded: false))
    var data = Data()
    // The reader of property lists refuses larger files.
    while data.count <= PropertyListValue.maximumBytes {
      let part = try file.read(upTo: 1 << 16)
      if part.isEmpty { break }
      data.append(contentsOf: part)
    }
    return data
  }

  private static func conclusion(for error: any Error) -> JobConclusion {
    switch error {
    case is CancellationError: JobConclusion(.cancelled)
    case GoIOS.Problem.timedOut: JobConclusion(.timedOut)
    default: JobConclusion(.infrastructureError, reason: describe(error))
    }
  }

  private static func describe(_ error: any Error) -> String {
    switch error {
    case let refusal as Refusal: refusal.reason
    case GoIOS.Problem.failed(let reason): reason
    case GoIOS.Problem.tooMuchOutput: "The tests or go-ios wrote too much output"
    case GoIOS.Problem.timedOut: "The iPhone did not answer in time"
    case GoIOS.Problem.unknownProgram: "This version of go-ios is not known"
    case let problem as XCTestRunFile.Refusal: "The test settings cannot be used: \(problem)"
    default: String(describing: error).bounded(to: 500)
    }
  }
}

extension ArtifactManifest.AppNames {
  /// Whether go-ios could take one app for the other, or an installation would replace it.
  func conflicts(with app: GoIOS.App) -> Bool {
    if bundleIdentifier.string == app.identifier { return true }
    guard let name = app.name, !name.isEmpty else { return false }
    return name == bundleName
  }
}

private struct Deadline: Sendable {
  private let end: ContinuousClock.Instant

  init(_ seconds: Int) { self.init(.seconds(seconds)) }
  init(_ duration: Duration) { end = .now + duration }

  func remaining() throws -> Duration {
    let rest = end - .now
    guard rest > .zero else { throw GoIOS.Problem.timedOut }
    return rest
  }

  /// Repeats the operation until it works. At the end, throws what went wrong last.
  func retry(_ operation: @Sendable () async throws -> Void) async throws {
    while true {
      do { return try await operation() } catch {
        guard end - .now > .seconds(1) else { throw error }
      }
      try? await Task.sleep(for: .milliseconds(500))
    }
  }
}
