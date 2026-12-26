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
    if wait {
      return try await withCoordinator { connection, token in
        let request = try await upload(url, connection, token: token)
        return try await follow(connection, token: token) {
          try await submit(request, connection, token: token)
        }
      }.end(json: json)
    }
    let status = try await withCoordinator { connection, token in
      try await submit(
        try await upload(url, connection, token: token), connection, token: token)
    }
    // Without the message, a script could submit the same tests again.
    let message = "The job \(status.job.id) was submitted."
    if json {
      try showJSON(JobSummary(status), otherwise: message)
    } else {
      show("\(status.job.id)", otherwise: message)
    }
  }

  private func upload(
    _ url: URL, _ connection: CoordinatorConnection, token: Secret
  ) async throws -> JobRequest {
    let products = try Products(at: url)
    var isFirst = true
    let artifact = try await connection.upload(products, token: token) { part in
      let size = part.bytes.formatted(.byteCount(style: .file))
      warn("\(isFirst ? "Files" : "More files") to upload: \(part.files) (\(size)) ...")
      isFirst = false
    }
    return JobRequest(work: .iOSDeviceTests(artifact: artifact, deviceRequirements: [:]))
  }

  private func submit(
    _ request: JobRequest, _ connection: CoordinatorConnection, token: Secret
  ) async throws -> JobStatus {
    do { return try await connection.submit(request, token: token) } catch {
      if case ClientFailure.refused = error { throw error }
      warn("The coordinator may have the job already. Check with \"xlc jobs\".")
      throw error
    }
  }
}
