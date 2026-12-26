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
  /// How long no app may appear after an installation that was stopped.
  var settlingTime = Duration.seconds(10)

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
  ///     afterwards. It must return soon, because the apps stay until then.
  /// - Returns: The result, also after a cancellation. The iPhone is clean by then, or
  ///   ``Result/deviceProblem`` says why not.
  public func run(
    confirmStart: @escaping @Sendable () async throws -> Bool = { true },
    onConclusion: @Sendable (JobConclusion) async -> Void = { _ in }
  ) async -> Result {
    let empty = TestReport(cases: [])
    var plan: Plan
    let deadline: Deadline
    do {
      let preparation = Deadline(limits.preparation)
      plan = try await prepare(preparation)
      guard let mayStart = try await withTimeout(try preparation.remaining(), confirmStart) else {
        throw GoIOS.Problem.timedOut
      }
      guard mayStart else { throw CancellationError() }
      deadline = Deadline(limits.run)
      // The answer can take a while, and the owner can install an app in the meantime.
      plan.installedBefore = try await installedApps(besides: plan.apps, deadline)
      try leases.take(plan.lease, of: goIOS.udid)
    } catch {
      let conclusion = Self.conclusion(for: Task.isCancelled ? CancellationError() : error)
      await onConclusion(conclusion)
      return Result(conclusion: conclusion, report: empty, deviceProblem: nil)
    }

    var report = empty
    var lease = plan.lease
    let conclusion: JobConclusion
    do {
      lease.paths = try await install(plan, deadline)
      lease.isInstalled = true
      try leases.update(lease, of: goIOS.udid)
      (conclusion, report) = try await test(plan, deadline)
    } catch {
      // Whatever else went wrong at the same time, the user wanted the end.
      conclusion = Self.conclusion(for: Task.isCancelled ? CancellationError() : error)
    }
    await onConclusion(conclusion)
    // In a task of its own, because a cancelled job must be cleaned up too.
    let problem = await Task { [lease] in await cleanUp(lease) }.value
    return Result(conclusion: conclusion, report: report, deviceProblem: problem)
  }

  /// Removes what an earlier run of this program left on the iPhone. Call this before the first job.
  ///
  /// The iPhone does not say who installed an app. If the installation was interrupted and the owner has
  /// installed one of these apps since, it is removed too.
  ///
  /// - Parameter onRemoval: Hears which apps are removed, if there are any.
  /// - Returns: Why the iPhone cannot take a job, or `nil`.
  public static func recover(
    _ goIOS: GoIOS, leases: DeviceLeases, limit: Duration = .seconds(60),
    settlingTime: Duration = .seconds(10),
    onRemoval: @Sendable ([BundleIdentifier]) -> Void = { _ in }
  ) async throws(CancellationError) -> String? {
    do {
      guard let lease = try leases.lease(of: goIOS.udid) else { return nil }
      if !lease.bundles.isEmpty { onRemoval(lease.bundles) }
      try await cleanUp(lease, on: goIOS, leases, settlingTime, Deadline(limit))
      return nil
    } catch {
      if Task.isCancelled { throw CancellationError() }
      return "An earlier job could not be cleaned up: \(describe(error))"
    }
  }

  // MARK: Steps

  private struct Plan {
    let usesSwiftTesting: Bool
    let apps: [ArtifactManifest.AppNames]
    let lease: DeviceLeases.Lease
    let settings: XCTestRunFile
    let uiTargetAppName: String?
    var installedBefore: Set<String>
  }

  /// Changes nothing on the iPhone.
  private func prepare(_ deadline: Deadline) async throws -> Plan {
    let settings = try XCTestRunFile(read(manifest.xctestrun), in: manifest)
    let testBundle = artifact.appending(path: try settings.testBundlePath.string)
    let usesSwiftTesting = try SwiftTesting.isUsed(
      byTestBundle: testBundle.path(percentEncoded: false))
    if usesSwiftTesting { try settings.checkForSwiftTesting() }
    var apps: [ArtifactManifest.AppNames] = []
    var uiTargetAppName: String?
    // go-ios lists the content of all of them. The list must not become too large to be read.
    guard manifest.bundles.count <= 50 else { throw Refusal("The job has more than 50 apps") }
    var size = 0
    for bundle in manifest.bundles {
      let infoPlist = try read(bundle.path.appending("Info.plist"))
      size += infoPlist.count
      guard size <= 4 << 20 else {
        throw Refusal("The Info.plist files of the apps have more than 4 MB")
      }
      let names = try manifest.appNames(infoPlist: infoPlist, of: bundle)
      if let name = names.bundleName, apps.contains(where: { $0.bundleName == name }) {
        throw Refusal("Two apps of the job have the name \(name.neutralizedForTerminal)")
      }
      if bundle.path == settings.uiTargetAppPath { uiTargetAppName = names.bundleName }
      apps.append(names)
    }

    // go-ios would only say that it got no process ID.
    guard try await !goIOS.info(timeout: try deadline.remaining()).isLocked else {
      throw Refusal("The iPhone is locked. Unlock it, and keep it from locking itself")
    }
    return Plan(
      usesSwiftTesting: usesSwiftTesting, apps: apps,
      lease: .init(bundles: apps.map(\.bundleIdentifier)), settings: settings,
      uiTargetAppName: uiTargetAppName,
      installedBefore: try await installedApps(besides: apps, deadline))
  }

  /// The identifiers of the apps on the iPhone. Fails if one could be taken for an app of the job.
  private func installedApps(
    besides apps: [ArtifactManifest.AppNames], _ deadline: Deadline
  ) async throws -> Set<String> {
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
    return Set(installed.map(\.identifier))
  }

  /// Returns where the iPhone has stored the apps.
  private func install(_ plan: Plan, _ deadline: Deadline) async throws -> Set<String> {
    for bundle in manifest.bundles {
      let path = artifact.appending(path: bundle.path.string, directoryHint: .isDirectory)
      try await goIOS.install(path, timeout: try deadline.remaining())
    }
    // Less than the cleanup allows. If the apps of the job make the list slow, their places have to stay
    // unknown, because only then the cleanup removes them without the list.
    let all = try await goIOS.apps(
      timeout: min(try deadline.remaining(), goIOS.listPatience * 2 / 3))
    let new = all.filter { !plan.installedBefore.contains($0.identifier) }
    let expected = Set(plan.apps.map(\.bundleIdentifier.string))
    guard Set(new.map(\.identifier)) == expected, new.count == expected.count,
      plan.installedBefore.isSubset(of: all.map(\.identifier)),
      plan.apps.allSatisfy({ app in
        app.bundleName == nil
          || new.contains {
            $0.identifier == app.bundleIdentifier.string && $0.name == app.bundleName
          }
      })
    else { throw Refusal("Other apps than expected are on the iPhone after the installation") }
    let paths = new.compactMap(\.path)
    guard paths.count == new.count else { throw Refusal("The iPhone does not say where an app is") }
    return Set(paths)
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
      file, in: directory, testLog: testLog,
      swiftTesting: plan.usesSwiftTesting ? plan.settings : nil, timeout: try deadline.remaining()
    ).read()
    var staysConnected = true
    if case .interrupted = reading {
      try await Task.sleep(for: pauseAfterLoss)
      // This can go on after the time limit. The tests are over, and their result is almost known.
      staysConnected = await isConnected(through: tunnel)
      try Task.checkCancellation()
    }
    return reading.conclusion(staysConnected: staysConnected)
  }

  private func isConnected(through tunnel: GoIOS.Tunnel) async -> Bool {
    // The agent can keep listing a dead tunnel (issue #47), so the iPhone has to answer as well.
    guard (try? await goIOS.processes(timeout: .seconds(10))) != nil else { return false }
    return (try? await goIOS.tunnel(timeout: .seconds(10))) == tunnel
  }

  private func cleanUp(_ lease: DeviceLeases.Lease) async -> String? {
    do {
      try await Self.cleanUp(lease, on: goIOS, leases, settlingTime, Deadline(limits.cleanup))
      return nil
    } catch { return "The iPhone could not be cleaned up: \(Self.describe(error))" }
  }

  /// Gives the lease up only after everything of the job is gone.
  private static func cleanUp(
    _ lease: DeviceLeases.Lease, on goIOS: GoIOS, _ leases: DeviceLeases,
    _ settlingTime: Duration, _ deadline: Deadline
  ) async throws {
    var lease = lease
    try await remove(&lease, from: goIOS, leases, deadline)
    if !lease.isInstalled {
      let end = ContinuousClock.now + settlingTime
      while ContinuousClock.now < end {
        try await Task.sleep(for: min(.seconds(1), settlingTime))
        try await remove(&lease, from: goIOS, leases, deadline)
      }
    }
    // If the rest takes longer, the next attempt must not remove an app that the owner installs now.
    lease.bundles = []
    lease.isInstalled = true
    try leases.update(lease, of: goIOS.udid)
    let paths = lease.paths
    try await deadline.retry {
      let left = try await goIOS.processes(timeout: try deadline.remaining()).contains { process in
        // Bytes, because a mark at the beginning of a name would join the slash.
        paths.contains { process.path.utf8.starts(with: ($0 + "/").utf8) }
      }
      if left { throw Refusal("A program of the job is still running") }
    }
    try leases.release(goIOS.udid)
  }

  /// `uninstall` reports success also for a missing app, so only the list shows what happened.
  private static func remove(
    _ lease: inout DeviceLeases.Lease, from goIOS: GoIOS, _ leases: DeviceLeases,
    _ deadline: Deadline
  ) async throws {
    guard !lease.bundles.isEmpty else { return }
    // After a complete installation, the list was read in time with all these apps in it. Then they are
    // not the reason if it cannot be read, and an app of the owner could have replaced one.
    let isPlaceKnown = lease.isInstalled && !lease.paths.isEmpty
    try await deadline.retry {
      let installed: [GoIOS.App]
      do {
        let remaining = try deadline.remaining()
        installed = try await goIOS.apps(
          timeout: isPlaceKnown ? remaining : min(remaining, goIOS.listPatience))
      } catch {
        // One of the apps can be the reason, so nobody could ever remove it.
        switch error {
        case _ where isPlaceKnown: break
        case GoIOS.Problem.unreadable, GoIOS.Problem.tooMuchOutput, GoIOS.Problem.timedOut:
          for bundle in lease.bundles {
            try await goIOS.uninstall(bundle, timeout: try deadline.remaining())
          }
        default: break
        }
        throw error
      }
      // An app of the owner that has replaced one of the job is somewhere else.
      let own = installed.filter { app in
        !isPlaceKnown || app.path.map(lease.paths.contains) ?? true
      }
      let left = lease.bundles.filter { bundle in own.contains { $0.identifier == bundle.string } }
      guard !left.isEmpty else { return }
      // Afterwards, the iPhone no longer says where they were.
      let paths = own.filter { app in left.contains { $0.string == app.identifier } }
        .compactMap(\.path)
      if !lease.paths.isSuperset(of: paths) {
        lease.paths.formUnion(paths)
        try leases.update(lease, of: goIOS.udid)
      }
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

  static func conclusion(for error: any Error) -> JobConclusion {
    switch error {
    case is CancellationError: JobConclusion(.cancelled)
    case GoIOS.Problem.timedOut: JobConclusion(.timedOut)
    default: JobConclusion(.infrastructureError, reason: describe(error))
    }
  }

  static func describe(_ error: any Error) -> String {
    switch error {
    case let refusal as Refusal: refusal.reason
    case let problem as GoIOS.Problem: problem.description
    case XCTestRunFile.Refusal.swiftTesting(let limit):
      "These settings cannot be used with Swift Testing: \(limit)"
    case let problem as XCTestRunFile.Refusal: "The test settings cannot be used: \(problem)"
    // These contain paths of this PC, and the client gets to see the text.
    case let error as CocoaError: "A file on the PC could not be used (\(error.code.rawValue))"
    case let error as NSError where type(of: error) == NSError.self:
      "The PC refused an operation (\(error.domain) \(error.code))"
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
  func retry(_ operation: () async throws -> Void) async throws {
    var problem: (any Error)?
    while true {
      do { return try await operation() } catch {
        // The last attempt can run out of time. What went wrong before says more.
        if problem == nil || error as? GoIOS.Problem != .timedOut { problem = error }
        guard end - .now > .seconds(1), !Task.isCancelled else { throw problem ?? error }
      }
      try? await Task.sleep(for: .milliseconds(500))
    }
  }
}
