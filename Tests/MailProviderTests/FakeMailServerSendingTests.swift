import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import Testing

/// A message written to a new temporary file.
private func messageFile(subject: String) throws -> OutgoingMessageFile {
  let text = "Subject: \(subject)\r\nMessage-ID: <\(subject)@example.test>\r\n\r\nHello\r\n"
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("fake-sending-\(UUID().uuidString).eml")
  try Data(text.utf8).write(to: url)
  return OutgoingMessageFile(
    file: url, byteCount: text.utf8.count, hasNonASCIIAddresses: false, contains8BitBytes: false)
}

private let envelope = SubmissionEnvelope(
  sender: "alice@example.test", recipients: ["bob@example.test"])

/// The fake's outgoing side and its adding of messages to mailboxes: every outcome and failure
/// can be scripted for one account while another account's server goes on normally.
@Suite(.timeLimit(.minutes(1)))
struct FakeMailServerSendingTests {
  @Test func everySubmissionOutcomeCanBeScriptedForOneAccount() async throws {
    let failures: [OutgoingFailure] = [
      OutgoingFailure(.noAnswer(.connectFailed), detail: "refused"),
      OutgoingFailure(.noAnswer(.secureConnectionFailed), detail: "untrusted"),
      OutgoingFailure(.noAnswer(.timedOut), detail: "timed out"),
      OutgoingFailure(.noAnswer(.connectionLost), detail: "reset"),
      OutgoingFailure(.noAnswer(.invalidAnswer), detail: "garbage"),
      OutgoingFailure(.noAnswer(.cancelled), detail: "cancelled"),
      OutgoingFailure(.credentialUnavailable, detail: "locked"),
      OutgoingFailure(.refused(temporary: true), serverText: "4.3.0 later", detail: "451"),
      OutgoingFailure(.refused(temporary: false), serverText: "5.7.1 spam", detail: "554"),
      OutgoingFailure(
        .recipientRefused(address: "bob@example.test", temporary: true), serverText: "busy",
        detail: "450"),
      OutgoingFailure(
        .recipientRefused(address: "bob@example.test", temporary: false),
        serverText: "no such user", detail: "550"),
      OutgoingFailure(.recipientLimit(accepted: 1, limit: 1), serverText: "1 max", detail: "452"),
      OutgoingFailure(.tooLarge(limit: 1_000), serverText: "too big", detail: "552"),
      OutgoingFailure(.tooLarge(limit: nil), detail: "over the announced limit"),
      OutgoingFailure(.authenticationRejected, serverText: "5.7.8 bad", detail: "535"),
      OutgoingFailure(.credentialsMissing, detail: "none stored"),
      OutgoingFailure(.notConfigured, detail: "no outgoing server"),
      OutgoingFailure(.notOffered(.secureConnectionUpgrade), detail: "no STARTTLS"),
      OutgoingFailure(.notOffered(.signInMethod(offered: ["GSSAPI"])), detail: "no PLAIN"),
      OutgoingFailure(.notOffered(.nonASCIIAddresses), detail: "no SMTPUTF8"),
      OutgoingFailure(.notOffered(.eightBitContent), detail: "no 8BITMIME"),
      OutgoingFailure(.invalidRequest, detail: "no recipient"),
    ]
    let outcomes: [SubmissionOutcome] =
      failures.map { .notSent($0) } + [
        .mayHaveBeenAccepted(OutgoingFailure(.noAnswer(.connectionLost), detail: "after DATA")),
        .accepted(serverText: "250 2.0.0 queued as 42"),
      ]
    let alice = FakeMailServer()
    let bob = FakeMailServer()
    let message = try messageFile(subject: "scripted")
    defer { try? FileManager.default.removeItem(at: message.file) }
    for outcome in outcomes {
      alice.scriptSubmissionNext(outcome, server: nil)
      let failing = await FakeMailProvider(server: alice).submit(message, envelope: envelope)
      #expect(failing == SubmissionResult(outcome: outcome, server: nil))
      let other = await FakeMailProvider(server: bob).submit(message, envelope: envelope)
      #expect(other.outcome == FakeMailServer.defaultAcceptance)
      #expect(other.server == FakeMailServer.defaultOutgoingInfo)
    }
    #expect(alice.submissions.map(\.outcome) == outcomes)
    #expect(alice.acceptedSubmissions.count == 1)
    #expect(bob.acceptedSubmissions.count == outcomes.count)
    #expect(bob.submissions.allSatisfy { $0.envelope == envelope })
    #expect(bob.submissions.first?.content == (try Data(contentsOf: message.file)))
    #expect(alice.calls.filter { $0 == .submit(envelope) }.count == outcomes.count)
  }

  @Test func unreadableFilesAndMissingRecipientsAreRefused() async throws {
    let alice = FakeMailServer()
    let bob = FakeMailServer()
    let missing = OutgoingMessageFile(
      file: FileManager.default.temporaryDirectory.appendingPathComponent(
        "fake-sending-missing-\(UUID().uuidString).eml"),
      byteCount: 10, hasNonASCIIAddresses: false, contains8BitBytes: false)
    let message = try messageFile(subject: "fine")
    defer { try? FileManager.default.removeItem(at: message.file) }
    for (file, recipients) in [(missing, ["bob@example.test"]), (message, [])] {
      let result = await FakeMailProvider(server: alice).submit(
        file, envelope: SubmissionEnvelope(sender: "alice@example.test", recipients: recipients))
      guard case .notSent(let failure) = result.outcome else {
        Issue.record("accepted")
        continue
      }
      #expect(failure.reason == .invalidRequest)
    }
    #expect(
      await FakeMailProvider(server: bob).submit(message, envelope: envelope).outcome
        == FakeMailServer.defaultAcceptance)
    #expect(alice.acceptedSubmissions.isEmpty)
  }

  @Test func aHungSubmissionAnswersCancelledNotSent() async throws {
    let alice = FakeMailServer()
    let bob = FakeMailServer()
    let message = try messageFile(subject: "hung")
    defer { try? FileManager.default.removeItem(at: message.file) }
    alice.hangNext(.submit)
    let hung = Task { await FakeMailProvider(server: alice).submit(message, envelope: envelope) }
    await alice.waitForHangingCalls()
    #expect(
      await FakeMailProvider(server: bob).submit(message, envelope: envelope).outcome
        == FakeMailServer.defaultAcceptance)
    hung.cancel()
    #expect(
      await hung.value.outcome
        == .notSent(OutgoingFailure(.noAnswer(.cancelled), detail: "the submission was cancelled")))
    #expect(alice.submissions.isEmpty)
  }

  @Test func checksAndFilingFollowTheServer() async throws {
    let alice = FakeMailServer()
    let bob = FakeMailServer()
    let rejected = OutgoingFailure(.authenticationRejected, serverText: "bad", detail: "535")
    alice.failOutgoingCheckNext(rejected)
    do {
      _ = try await FakeMailProvider(server: alice).checkOutgoingServer()
      Issue.record("the check succeeded")
    } catch {
      #expect(error == rejected)
    }
    let small = OutgoingServerInfo(
      sizeLimit: 1_000, acceptsNonASCIIAddresses: false, accepts8BitContent: false)
    bob.setOutgoingInfo(small)
    #expect(try await FakeMailProvider(server: bob).checkOutgoingServer() == small)
    // A scripted failure is used once.
    #expect(
      try await FakeMailProvider(server: alice).checkOutgoingServer()
        == FakeMailServer.defaultOutgoingInfo)
    #expect(alice.calls.filter { $0 == .checkOutgoingServer }.count == 2)

    #expect(!FakeMailProvider(server: alice).filesSentMessagesItself)
    bob.setFilesSentMessagesItself(true)
    #expect(FakeMailProvider(server: bob).filesSentMessagesItself)
    #expect(!FakeMailProvider(server: alice).filesSentMessagesItself)
  }

  @Test func anAddedMessageIsStoredAndItsUIDReportedWhenTheServerCan() async throws {
    let alice = FakeMailServer()
    let bob = FakeMailServer()
    bob.setReportsNewUIDs(false)
    let message = try messageFile(subject: "filed")
    defer { try? FileManager.default.removeItem(at: message.file) }
    let date = Date(timeIntervalSince1970: 1_790_000_000)

    let aliceSession = try await FakeMailProvider(server: alice).openSession()
    let validity = try await aliceSession.status(of: "Sent").validity
    let added = try await aliceSession.appendMessage(
      from: message.file, to: "Sent", flags: [.seen], receivedDate: date)
    #expect(added == .reported(validity: validity, uid: 1))
    let header = alice.header(uid: 1, in: "Sent")
    #expect(header?.subject == "filed")
    #expect(header?.messageIDHeader == "<filed@example.test>")
    #expect(header?.flags == [.seen])
    #expect(header?.receivedDate == date)
    #expect(alice.body(uid: 1, in: "Sent") == (try Data(contentsOf: message.file)))
    #expect(alice.calls.contains(.appendMessage("Sent", flags: [.seen])))

    let bobSession = try await FakeMailProvider(server: bob).openSession()
    #expect(
      try await bobSession.appendMessage(
        from: message.file, to: "Sent", flags: [], receivedDate: nil) == .notReported)
    #expect(bob.uids(in: "Sent").count == 1)
    await aliceSession.close()
    await bobSession.close()
  }

  @Test func addingCanFailForOneAccountWhileTheOtherSucceeds() async throws {
    let alice = FakeMailServer()
    let bob = FakeMailServer()
    let message = try messageFile(subject: "failing")
    defer { try? FileManager.default.removeItem(at: message.file) }
    let bobSession = try await FakeMailProvider(server: bob).openSession()
    func bobAdds() async throws {
      let added = try await bobSession.appendMessage(
        from: message.file, to: "Sent", flags: [], receivedDate: nil)
      guard case .reported = added else {
        Issue.record("bob's message was not reported")
        return
      }
    }

    // No such mailbox.
    let session = try await FakeMailProvider(server: alice).openSession()
    await #expect {
      try await session.appendMessage(
        from: message.file, to: "Missing", flags: [], receivedDate: nil)
    } throws: {
      let error = $0 as? MailProviderError
      return error?.kind == .mailboxNotFound && error?.mailbox == "Missing"
    }
    try await bobAdds()

    // A scripted refusal: nothing is added.
    let refusal = MailProviderError(.permanent, "NO [OVERQUOTA]", sessionEnded: false)
    alice.failNext(.appendMessage, with: refusal)
    await #expect {
      try await session.appendMessage(from: message.file, to: "Sent", flags: [], receivedDate: nil)
    } throws: { ($0 as? MailProviderError)?.kind == .permanent }
    #expect(alice.uids(in: "Sent").isEmpty)
    try await bobAdds()

    // A lost answer: the message is added, the session ends.
    alice.loseAnswerNext(.appendMessage)
    await #expect {
      try await session.appendMessage(from: message.file, to: "Sent", flags: [], receivedDate: nil)
    } throws: { ($0 as? MailProviderError)?.sessionEnded == true }
    #expect(alice.uids(in: "Sent").count == 1)
    try await bobAdds()

    #expect(bob.uids(in: "Sent").count == 3)
    await session.close()
    await bobSession.close()
  }
}
