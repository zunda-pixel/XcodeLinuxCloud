import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudCore

struct Submit: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Sends tests that Xcode built and signed, and submits a job for them.",
    discussion: """
      Build the tests with "xcodebuild build-for-testing" for a device first. This command sends \
      only the .xctestrun file and the apps that it names, and only files that the coordinator does \
      not have yet. It prints the ID of the job. With --wait, it also waits for the end and shows the \
      results. \(Wait.exitCodes)
      """)

  @Argument(
    help: "The directory of the products, which contains the .xctestrun file, or that file.",
    completion: .file())
  var path: String
  @Flag(help: "Waits until the job has ended, and shows its results. Ctrl-C cancels the job.")
  var wait = false
  @Flag(help: "Prints JSON for other programs.")
  var json = false

  func run() async throws {
    // An unset variable in a script would otherwise mean the current directory.
    guard !path.isEmpty else { throw UsageError("The path of the products is empty.") }
    let url = URL(filePath: path)
    // The pairing comes first, because reading the products can take a while.
    let status = try await withCoordinator { connection, token in
      let products = try Products(at: url)
      var isFirst = true
      let artifact = try await connection.upload(products, token: token) { part in
        let size = part.bytes.formatted(.byteCount(style: .file))
        warn("\(isFirst ? "Files" : "More files") to upload: \(part.files) (\(size)) ...")
        isFirst = false
      }
      let work = JobRequest.Work.iOSDeviceTests(artifact: artifact, deviceRequirements: [:])
      do { return try await connection.submit(JobRequest(work: work), token: token) } catch {
        if case ClientFailure.refused = error { throw error }
        warn("The coordinator may have the job already. Check with \"xlc jobs\".")
        throw error
      }
    }
    let id = status.job.id
    if wait {
      warn("Submitted the job \(id).")
      return try await withCoordinator { try await follow(id, $0, token: $1) }.end(json: json)
    }
    // Without the message, a script could submit the same tests again.
    let message = "The job \(status.job.id) was submitted."
    if json {
      try showJSON(JobSummary(status), otherwise: message)
    } else {
      show("\(status.job.id)", otherwise: message)
    }
  }
}
