// The system's charset decoder is Apple-only: without Darwin there is nothing to wire in yet.
#if canImport(Darwin)
  import Foundation
  import MailContentApple
  import MailModel
  import MailProviderTestSupport
  import Testing

  @testable import MailCLI

  /// A message in charsets the built-in tables lack, through the command-line client with its
  /// default environment, which holds the system's decoder.
  @Suite(.timeLimit(.minutes(1)))
  struct AdditionalCharsetCommandTests {
    /// 件名テスト in ISO-2022-JP, as an encoded-word.
    static let encodedSubject = "=?ISO-2022-JP?B?GyRCN29MPiVGJTklSBsoQg==?="

    /// A Shift_JIS body (本文です。) under an ISO-2022-JP subject.
    static let body =
      Data(
        ("From: Sender <sender@example.test>\r\n"
          + "Subject: \(encodedSubject)\r\n"
          + "MIME-Version: 1.0\r\n"
          + "Content-Type: text/plain; charset=Shift_JIS\r\n"
          + "Content-Transfer-Encoding: 8bit\r\n\r\n").utf8)
      + Data([150, 123, 149, 182, 130, 197, 130, 183, 129, 66, 13, 10])

    @Test func theEnvironmentHoldsTheSystemDecoder() throws {
      let harness = try Harness()
      let environment = harness.environment(output: CapturedOutput(), errors: CapturedOutput())
      #expect(environment.additionalCharsets is SystemCharsetDecoder)
    }

    @Test func showAndMessagesReadJapaneseCharsets() async throws {
      let harness = try Harness()
      let server = FakeMailServer()
      // The header as sync stores it: the built-in tables cannot decode the subject.
      server.append(
        MessageHeader(
          uid: 1, messageIDHeader: "<charset@example.test>", subject: Self.encodedSubject,
          from: [EmailAddress(name: "Sender", address: "sender@example.test")],
          receivedDate: harness.clock.now.addingTimeInterval(-3_600),
          size: Int64(Self.body.count)),
        body: Self.body, to: "INBOX")
      try await harness.addAccount("alice@example.test", password: "a", server: server)
      let sync = await harness.run(["sync", "--bodies"])
      try #require(sync.status == 0, "\(sync.errors)")

      let table = await harness.run(["messages"])
      #expect(table.status == 0, "\(table.errors)")
      #expect(table.output.contains("件名テスト"), "\(table.output)")
      #expect(!table.output.contains("=?ISO-2022-JP?"), "\(table.output)")
      let listed = try json(await harness.run(["messages", "--json"]).output)
      let messages = try #require(listed["messages"] as? [[String: Any]])
      #expect(messages.first?["subject"] as? String == "件名テスト")

      let id = try await messageReference(harness, uid: 1)
      let shown = await harness.run(["show", id, "--text"])
      #expect(shown.status == 0, "\(shown.errors)")
      #expect(shown.output.contains("Subject: 件名テスト\n"), "\(shown.output)")
      #expect(shown.output.contains("本文です。"), "\(shown.output)")
      #expect(!shown.output.contains("\u{FFFD}"), "\(shown.output)")
    }
  }
#endif
