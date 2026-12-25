import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCore

struct Submit: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Sends tests that Xcode built and signed, and submits a job for them.",
    discussion: """
      Build the tests with "xcodebuild build-for-testing" for a device first. This command sends \
      only the .xctestrun file and the apps that it names, and only files that the coordinator does \
      not have yet. It prints the ID of the job and does not wait for the job.
      """)

  @Argument(
    help: "The directory of the products, which contains the .xctestrun file, or that file.",
    completion: .file())
  var products: String
  @Flag(help: "Prints JSON for other programs.")
  var json = false

  func run() async throws {
    let products = try Products(at: URL(filePath: products))
    let status = try await withCoordinator { connection, token in
      let artifact = try await connection.upload(products, token: token) { part in
        let size = part.bytes.formatted(.byteCount(style: .file))
        warn("Files to upload: \(part.files) (\(size)) ...")
      }
      let work = JobRequest.Work.iOSDeviceTests(artifact: artifact, deviceRequirements: [:])
      do { return try await connection.submit(JobRequest(work: work), token: token) } catch {
        if let failure = error as? ClientFailure, case .unreachable = failure {
          warn("The coordinator may have the job already. Check with \"xlc jobs\".")
        }
        throw error
      }
    }
    if json { try showJSON(JobSummary(status)) } else { show("\(status.job.id)") }
  }
}
