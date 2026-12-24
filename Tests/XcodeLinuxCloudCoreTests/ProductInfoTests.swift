import Testing
import XcodeLinuxCloudCore

@Suite("Product information")
struct ProductInfoTests {
  @Test("An unreleased build identifies itself as a development version")
  func developmentVersion() {
    #expect(ProductInfo.name == "XcodeLinuxCloud")
    #expect(ProductInfo.version.hasSuffix("-dev"))
  }
}
