// The system's charset decoder is Apple-only: without Darwin there is nothing to wire in yet.
#if canImport(Darwin)
  import Foundation
  import MailContentApple
  import MailModel
  import MailProvider
  import MailProviderTestSupport
  import Testing

  @testable import MailAppModel

  /// A message in charsets the built-in tables lack, read through the app's model with the
  /// system's decoder in its environment, as the app's live environment has it.
  @MainActor
  @Suite(.timeLimit(.minutes(1)))
  struct AdditionalCharsetTests {
    private let servers = Servers()
    private static let host = "imap.example.test"

    /// 件名テスト in ISO-2022-JP, as an encoded-word.
    static let encodedSubject = "=?ISO-2022-JP?B?GyRCN29MPiVGJTklSBsoQg==?="

    /// A Shift_JIS body (本文です。) under an ISO-2022-JP subject.
    static let body =
      Data(
        ("From: =?ISO-2022-JP?B?GyRCOjk9UD9NGyhC?= <sender@example.test>\r\n"
          + "Subject: \(encodedSubject)\r\n"
          + "MIME-Version: 1.0\r\n"
          + "Content-Type: text/plain; charset=Shift_JIS\r\n"
          + "Content-Transfer-Encoding: 8bit\r\n\r\n").utf8)
      + Data([150, 123, 149, 182, 130, 197, 130, 183, 129, 66, 13, 10])

    @Test func aMessageInJapaneseCharsetsReadsAsText() async throws {
      let directory = TemporaryDirectory()
      defer { directory.remove() }
      let server = servers.add(Self.host, password: "secret")
      // The header as sync stores it: the built-in tables cannot decode these words.
      server.append(
        MessageHeader(
          uid: 1, subject: Self.encodedSubject,
          from: [
            EmailAddress(
              name: "=?ISO-2022-JP?B?GyRCOjk9UD9NGyhC?=", address: "sender@example.test")
          ],
          receivedDate: servers.clock.now.addingTimeInterval(-3_600),
          size: Int64(Self.body.count)),
        body: Self.body, to: "INBOX")
      var environment = servers.environment(.directory(directory.url))
      environment.additionalCharsets = SystemCharsetDecoder()
      let model = AppModel(environment: environment)
      await model.open()
      let form = model.makeAddAccountForm()
      form.emailAddress = "alice@example.test"
      form.host = Self.host
      form.password = "secret"
      await form.submit()
      guard case .added(let account) = form.state else {
        Issue.record("not added: \(form.state)")
        return
      }
      await model.startSync()
      await until { (model.syncStatus.accounts[account.id]?.bodies.completedRuns ?? 0) >= 1 }
      await until { model.mailboxes[account.id]?.first?.totalCount == 1 }
      let inbox = try #require(model.mailboxes[account.id]?.first)
      model.selectMailbox(inbox.id)
      let list = try #require(model.messageList)
      await until { !list.isLoading }
      let stored = try #require(list.messages.first)

      // The list decodes the words sync stored as written.
      #expect(stored.header.subject == Self.encodedSubject)
      #expect(
        MessageList.subject(of: stored, additionalCharsets: model.additionalCharsets) == "件名テスト")
      #expect(MessageList.sender(of: stored, additionalCharsets: model.additionalCharsets) == "差出人")
      #expect(MessageList.subject(of: stored) == Self.encodedSubject)

      // The reading view decodes the body and the header it parses.
      model.selectMessage(stored.id)
      await until { model.reader.readsUnderWay == 0 }
      let message = try #require(model.reader.message, "not loaded: \(model.reader.state)")
      #expect(message.subject == "件名テスト")
      #expect(message.from.first?.contains("差出人") == true, "\(message.from)")
      let document = try #require(message.document)
      #expect(document.contains("本文です。"), "\(document)")
    }
  }
#endif
