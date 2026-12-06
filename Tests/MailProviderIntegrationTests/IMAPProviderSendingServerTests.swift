import Foundation
import MailCredentials
import MailModel
import MailProvider
import Synchronization
import Testing

@testable import MailProviderIMAP

/// The test server's plaintext submission port and its users' addresses, from the `MAIL_TEST_*`
/// environment variables that `scripts/integration.sh` exports.
private struct SubmissionPort {
  var host: String
  var port: Int
  var alice: String
  var bob: String

  static func current() throws -> SubmissionPort {
    let environment = ProcessInfo.processInfo.environment
    return SubmissionPort(
      host: try #require(environment["MAIL_TEST_SMTP_HOST"]),
      port: try #require(environment["MAIL_TEST_SMTP_PORT"].flatMap(Int.init)),
      alice: try #require(environment["MAIL_TEST_ADDRESS1"]),
      bob: try #require(environment["MAIL_TEST_ADDRESS2"]))
  }
}

/// A message file for one test, removed when the value is released.
private final class TestMessage: Sendable {
  let bytes: [UInt8]
  let file: OutgoingMessageFile

  init(from sender: String, to recipient: String, subject: String) throws {
    let text =
      "From: Alice <\(sender)>\r\nTo: Bob <\(recipient)>\r\nSubject: \(subject)\r\n"
      + "Date: Thu, 28 May 2026 12:00:00 +0000\r\n"
      + "Message-ID: <\(UUID().uuidString)@example.test>\r\n"
      + "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
      + "First line.\r\n.A line starting with a dot\r\nLast line.\r\n"
    bytes = Array(text.utf8)
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("provider-sending-\(UUID().uuidString).eml")
    try Data(bytes).write(to: url)
    file = OutgoingMessageFile(
      file: url, byteCount: bytes.count, hasNonASCIIAddresses: false, contains8BitBytes: false)
  }

  deinit { try? FileManager.default.removeItem(at: file.file) }
}

/// Submitting, checking the outgoing server and adding messages to mailboxes, against the real
/// test server. In the serialized ``IMAPProviderServerTests`` suite, so that the test that kills
/// the server's session processes never hits these sessions.
extension IMAPProviderServerTests {
  private var testServer: ProviderTestServer { ProviderTestServer.current! }

  /// A provider for `user` with the plaintext IMAP and submission ports. The credential store
  /// holds the user's password as the account's secret, and `outgoingSecret` as a separate
  /// outgoing secret when given.
  private func sendingProvider(
    _ user: ProviderTestServer.User, outgoingSecret: String? = nil
  ) async throws -> IMAPProvider {
    let submission = try SubmissionPort.current()
    let store = InMemoryCredentialStore()
    try await store.setSecret(.password(user.password), for: user.accountID)
    if let outgoingSecret {
      try await store.setSeparateOutgoingSecret(.password(outgoingSecret), for: user.accountID)
    }
    return IMAPProvider(
      accountID: user.accountID,
      server: ServerSettings(
        host: testServer.host, port: testServer.plainPort, security: .none, username: user.name),
      outgoing: ServerSettings(
        host: submission.host, port: submission.port, security: .none, username: user.name),
      providerKind: .genericIMAP, credentialStore: store, options: testServer.options)
  }

  @Test func checkingTheOutgoingServerSignsInAndSendsNothing() async throws {
    let alice = try await sendingProvider(testServer.alice)
    let info = try await alice.checkOutgoingServer()
    #expect(info.sizeLimit != nil)
    #expect(info.accepts8BitContent)
    #expect(!alice.filesSentMessagesItself)

    // Bob's separate outgoing secret is wrong; his account's secret still opens his mailboxes.
    let bob = try await sendingProvider(testServer.bob, outgoingSecret: "not-bobs-password")
    do {
      _ = try await bob.checkOutgoingServer()
      Issue.record("a wrong password was accepted")
    } catch {
      #expect(error.reason == .authenticationRejected)
      #expect(error.category == .needsUser)
      #expect(error.serverText != nil)
      #expect(!error.description.contains("not-bobs-password"))
    }
    let session = try await bob.openSession()
    #expect(try await session.listMailboxes().contains { $0.path == "INBOX" })
    await session.close()
  }

  @Test func aSubmittedMessageArrivesInTheRecipientsInbox() async throws {
    let submission = try SubmissionPort.current()
    let subject = "provider-submit-\(UUID().uuidString)"
    let message = try TestMessage(from: submission.alice, to: submission.bob, subject: subject)

    // Bob's message to an unknown user is refused while alice's is sent.
    let bob = try await sendingProvider(testServer.bob)
    let refused = await bob.submit(
      message.file,
      envelope: SubmissionEnvelope(
        sender: submission.bob, recipients: ["nobody-\(UUID().uuidString.prefix(8))@example.test"]))
    guard case .notSent(let failure) = refused.outcome,
      case .recipientRefused(_, temporary: false) = failure.reason
    else {
      Issue.record("an unknown recipient: \(refused.outcome)")
      return
    }
    #expect(failure.serverText != nil)

    // Stopped at the moment before the message's end: the server drops it, nothing arrives.
    struct SaveFailed: Error {}
    let alice = try await sendingProvider(testServer.alice)
    let aliceEnvelope = SubmissionEnvelope(sender: submission.alice, recipients: [submission.bob])
    let stopped = await alice.submit(message.file, envelope: aliceEnvelope) { throw SaveFailed() }
    guard case .notSent(let stop) = stopped.outcome else {
      Issue.record("not stopped: \(stopped.outcome)")
      return
    }
    #expect(stop.reason == .stoppedBeforeCommitting)

    let moments = Mutex(0)
    let result = await alice.submit(message.file, envelope: aliceEnvelope) {
      moments.withLock { $0 += 1 }
    }
    guard case .accepted(let serverText) = result.outcome else {
      Issue.record("not accepted: \(result.outcome)")
      return
    }
    #expect(moments.withLock { $0 } == 1)
    #expect(!serverText.isEmpty)
    #expect(result.server?.sizeLimit != nil)

    // Delivered before the final reply (submission, relay and LMTP answer in turn): read it.
    let session = try await bob.openSession()
    let validity = try await session.status(of: "INBOX").validity
    let headers = try await session.fetchHeaders(
      in: "INBOX", validity: validity, uids: .all, options: HeaderFetchOptions()
    ) { try await $0.collect() }.joined()
    let arrived = headers.filter { $0.subject == subject }
    #expect(arrived.count == 1)
    if let uid = arrived.first?.uid {
      let body = try await session.fetchBody(in: "INBOX", validity: validity, uid: uid) {
        try await $0.collect()
      }
      // Delivery adds trace headers at the top.
      #expect(Array(body.joined()).suffix(message.bytes.count) == message.bytes[...])
      // Later suites read bob's INBOX: leave it as it was.
      try await session.removeMessages(in: "INBOX", validity: validity, uids: [uid...uid])
    }
    await session.close()
  }

  @Test func anAddedMessageIsReadBackByTheIdentifiersReturned() async throws {
    let submission = try SubmissionPort.current()
    let subject = "provider-append-\(UUID().uuidString)"
    let message = try TestMessage(from: submission.alice, to: submission.bob, subject: subject)
    let received = Date(timeIntervalSince1970: 1_780_000_000)

    // Bob adds to a mailbox he does not have while alice adds to her Sent.
    let bob = try await sendingProvider(testServer.bob).openSession()
    let missing = ProviderTestServer.uniqueMailbox("Missing")
    await #expect {
      try await bob.appendMessage(
        from: message.file.file, to: missing, flags: [], receivedDate: nil)
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .mailboxNotFound && error?.mailbox == missing
    }
    await bob.close()

    let alice = try await sendingProvider(testServer.alice).openSession()
    let added = try await alice.appendMessage(
      from: message.file.file, to: "Sent", flags: [.seen], receivedDate: received)
    await alice.close()
    guard case .reported(let validity, let uid) = added else {
      Issue.record("Dovecot reports APPENDUID, got \(added)")
      return
    }

    let reader = try await sendingProvider(testServer.alice).openSession()
    #expect(try await reader.status(of: "Sent").validity == validity)
    let headers = try await reader.fetchHeaders(
      in: "Sent", validity: validity, uids: [uid...uid], options: HeaderFetchOptions()
    ) { try await $0.collect() }.joined()
    #expect(headers.map(\.subject) == [subject])
    #expect(headers.first?.flags == [.seen])
    #expect(headers.first?.receivedDate == received)
    let body = try await reader.fetchBody(in: "Sent", validity: validity, uid: uid) {
      try await $0.collect()
    }
    #expect(Array(body.joined()) == message.bytes)
    await reader.close()
  }
}
