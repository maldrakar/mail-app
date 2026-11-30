import Testing

@testable import MailEngine

@Suite struct MailEngineTests {
  @Test func versionIsSemantic() {
    let parts = MailEngine.version.split(separator: ".", omittingEmptySubsequences: false)
    #expect(parts.count == 3)
    #expect(parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) })
  }

  @Test func versionIsPreRelease() {
    #expect(MailEngine.version.hasPrefix("0."))
  }
}
