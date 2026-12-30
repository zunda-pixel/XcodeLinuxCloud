import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudRunner

struct IPhone: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "iphone",
    abstract: "Prepares the connected iPhone for jobs.",
    discussion: """
      Not while the runner works. If the services are installed, use "sudo xlc-service iphone", which \
      stops it first.
      """,
    subcommands: [State.self, Pair.self, Mount.self])

  struct Options: ParsableArguments {
    @Option(name: .customLong("go-ios"), help: "The program \"ios\" of go-ios 1.3.2.")
    var goIOS: String

    /// go-ios opens no port here, so this works without a network of its own.
    func run(
      _ operation: @escaping @Sendable (DeviceSetup, Directories) async throws -> Void
    ) async throws {
      try checkRights()
      let directories = try Directories()
      defer { directories.remove() }
      let program = try GoIOS.verifiedCopy(of: URL(filePath: goIOS), in: directories.program)
      let task = Task {
        let udid = try await connectedDevice(program, directories.work)
        let goIOS = GoIOS(executable: program, udid: udid, directory: directories.work)
        try await operation(DeviceSetup(goIOS), directories)
      }
      do {
        try await withSignals([SIGINT, SIGTERM]) {
          task.cancel()
        } during: {
          try await task.value
        }
      } catch let error
        where error is DeviceUnavailable || error is GoIOS.Problem || error is DeviceSetup.Problem
      {
        warn("Error: \("\(error)".neutralizedForTerminal)")
        throw ExitCode(CommandStatus.unavailable)
      }
    }
  }

  struct State: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Shows whether the iPhone can run jobs.")
    @OptionGroup var options: Options

    func run() async throws {
      try await options.run { setup, _ in
        let state: DeviceSetup.State
        do { state = try await setup.state() } catch GoIOS.Problem.timedOut {
          // Says nothing about the pairing. See issue #79.
          warn("If the iPhone has restarted, \"sudo systemctl restart usbmuxd\" can help.")
          throw GoIOS.Problem.timedOut
        } catch let error as GoIOS.Problem {
          warn("The iPhone is probably not paired with this PC, see \"iphone pair\".")
          throw error
        }
        show("\(state.model) with iOS \(state.version), paired".neutralizedForTerminal)
        show(state.isLocked ? "Locked. Unlock it for jobs." : "Unlocked")
        switch state.developerImage {
        case .mounted: show("The developer disk image is mounted.")
        case .missing: show("The developer disk image is not mounted, see \"iphone mount\".")
        case .unknown(let reason):
          show("Developer disk image: unknown. \(reason)".neutralizedForTerminal)
        }
      }
    }
  }

  struct Pair: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Pairs the iPhone with this PC.",
      discussion: "Unlock the iPhone first, and accept on its screen within two minutes.")
    @OptionGroup var options: Options

    func run() async throws {
      try await options.run { setup, _ in
        guard (try? await setup.state()) == nil else {
          show("The iPhone is paired already.")
          return
        }
        show("Tap \"Trust\" on the iPhone and enter its passcode.")
        try await setup.pair()
        show("The iPhone is paired.")
      }
    }
  }

  struct Mount: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Mounts Apple's developer disk image on the iPhone.",
      discussion: """
        The iPhone loses it when it restarts. This asks a server of Apple for a signature. Read \
        docs/licensing.md first, because Apple's agreements probably prohibit this on Linux.
        """)
    @OptionGroup var options: Options
    @Option(help: "The directory of the image that contains BuildManifest.plist.")
    var image: String
    @Option(
      help: "The file \"Apple Inc. Root Certificate\" from apple.com/certificateauthority.")
    var rootCertificate: String

    func run() async throws {
      try await options.run { [image, rootCertificate] setup, directories in
        let state = try await setup.state()
        guard state.developerImage != .mounted else {
          show("A developer disk image is mounted already.")
          return
        }
        guard !state.isLocked else { throw DeviceSetup.Problem.locked }
        try await setup.mount(
          URL(filePath: image), certificate: URL(filePath: rootCertificate),
          directory: directories.agent)
        show("The developer disk image is mounted.")
      }
    }
  }
}
