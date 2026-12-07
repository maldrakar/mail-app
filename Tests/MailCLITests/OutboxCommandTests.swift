import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailCLI

/// `outbox`, `drafts`, the outbox in `status`, `account set-sent`, the Sent settings in
/// `account list`, `account remove` with unsent mail, and the hold that `sync --account`
/// releases (0026).
@Suite(.timeLimit(.minutes(1)))
struct OutboxCommandTests {
  private let alice = SendingRig.alice
  private let bob = SendingRig.bob

  /// Sends a message from Alice that the server does not take; returns its outbox entry.
  private func waiting(_ rig: SendingRig, subject: String = "Hello") async throws -> String {
    rig.alice.scriptSubmissionNext(.notSent(SendingRig.lost))
    let result = await rig.send(subject: subject)
    try #require(result.status == 0, "\(result.errors)")
    return try #require(try json(result.output)["entry"] as? String)
  }

  /// Sends a message from Alice that the server refuses for good; returns its draft.
  private func returned(_ rig: SendingRig) async throws -> String {
    rig.alice.scriptSubmissionNext(.notSent(SendingRig.refused))
    let result = await rig.send(to: "nosuch@example.test", text: "Hello Nobody.\n")
    try #require(result.status == 1, "\(result.output)")
    return try #require(try json(result.output)["draft"] as? String)
  }

  /// Holds Alice's sending with a rejected password; returns the entry held.
  private func held(_ rig: SendingRig) async throws -> String {
    rig.alice.scriptSubmissionNext(.notSent(SendingRig.rejected))
    let result = await rig.send()
    try #require(result.status == 2, "\(result.output)")
    return try #require(try json(result.output)["entry"] as? String)
  }

  // MARK: outbox

  @Test func theOutboxListsEachAccountsMessages() async throws {
    let rig = try await SendingRig()
    let empty = await rig.run(["outbox", "list"])
    #expect(empty.status == 0)
    #expect(empty.output == "The outboxes are empty.\n", "\(empty.output)")

    let entry = try await waiting(rig)
    let messages = try await rig.outboxMessages(alice)
    #expect(messages.count == 1)
    let message = try #require(messages.first)
    #expect(message["id"] as? String == entry)
    #expect(message["state"] as? String == "waiting")
    #expect(message["subject"] as? String == "Hello")
    #expect(message["held"] as? Bool == false)
    #expect((message["error"] as? [String: Any])?["code"] as? String == "network")
    #expect(try await rig.outboxMessages(bob).isEmpty)

    let text = await rig.run(["outbox", "list"])
    #expect(text.status == 0)
    #expect(text.output.contains("alice@example.test:"))
    #expect(!text.output.contains("bob@example.test:"))
    #expect(text.output.contains("Hello"))
    // The text of the message is not shown.
    #expect(!text.output.contains("Hello Bob."))

    let onlyBob = await rig.run(["outbox", "list", "--account", bob])
    #expect(onlyBob.output == "The outbox is empty.\n", "\(onlyBob.output)")
  }

  @Test func aMessageIsDiscardedOrReturnedToTheDrafts() async throws {
    let rig = try await SendingRig()
    let first = try await waiting(rig, subject: "First")
    let second = try await waiting(rig, subject: "Second")

    let discarded = await rig.run(["outbox", "discard", first, "--json"])
    #expect(discarded.status == 0, "\(discarded.errors)")
    #expect(try json(discarded.output)["discarded"] as? String == first)

    let back = await rig.run(["outbox", "return", second, "--json"])
    #expect(back.status == 0, "\(back.errors)")
    let draft = try #require(try json(back.output)["draft"] as? String)
    #expect(try await rig.outboxMessages(alice).isEmpty)
    #expect(try await rig.drafts(alice).map { $0["id"] as? String } == [draft])

    // An entry that is gone is not found.
    let again = await rig.run(["outbox", "discard", first, "--json"])
    #expect(again.status == 1)
    #expect(try errorCode(again) == "notFound")
    #expect(rig.alice.acceptedSubmissions.isEmpty)
  }

  @Test func aMessageThatMayHaveBeenSentIsMarkedSent() async throws {
    let rig = try await SendingRig()
    rig.alice.scriptSubmissionNext(.mayHaveBeenAccepted(SendingRig.lost))
    let result = await rig.send()
    let entry = try #require(try json(result.output)["entry"] as? String)

    // Only a message that may have been sent can be marked sent.
    let other = try await waiting(rig, subject: "Other")
    let refused = await rig.run(["outbox", "mark-sent", other, "--json"])
    #expect(refused.status == 1)
    #expect(try errorCode(refused) == "notAllowed")
    // A message that may have been sent cannot be taken back.
    let back = await rig.run(["outbox", "return", entry, "--json"])
    #expect(back.status == 1)
    #expect(try errorCode(back) == "notAllowed")
    #expect(back.errors.contains("may have been sent"), "\(back.errors)")

    let marked = await rig.run(["outbox", "mark-sent", entry, "--json"])
    #expect(marked.status == 0, "\(marked.errors)")
    let document = try json(marked.output)
    #expect(document["entry"] as? String == entry)
    #expect((document["account"] as? [String: Any])?["result"] as? String == "sent")
    // Its Sent copy is filed; nothing is sent again.
    #expect(rig.count(rig.alice) == 1)
    #expect(rig.alice.submissions.count == 2)
    #expect(try await rig.outboxMessages(alice).map { $0["id"] as? String } == [other])
  }

  /// Where the provider files sent mail itself, `outbox list` shows what the last look in Sent
  /// found for a message that may have been sent, as text and as `sentCopyCheck`: nothing
  /// before a look, then not found, then found once the provider filed it; never a change of
  /// state. Bob's provider files nothing: his message never gets the field.
  @Test func theLookInSentForAMessageThatMayHaveBeenSentIsShown() async throws {
    let rig = try await SendingRig()
    rig.alice.setFilesSentMessagesItself(true)
    for server in [rig.alice, rig.bob] {
      server.scriptSubmissionNext(.mayHaveBeenAccepted(SendingRig.lost))
    }
    let sent = await rig.send()
    let entry = try #require(try json(sent.output)["entry"] as? String)
    let fromBob = await rig.send(from: bob, to: alice)
    let bobs = try #require(try json(fromBob.output)["entry"] as? String)
    let messageID = try #require(
      try await rig.outboxMessages(alice).first?["messageId"] as? String)

    let synced = await rig.run(["sync"])
    #expect(synced.status == 0, "\(synced.errors)")
    let notFound = try #require(try await rig.outboxMessages(alice).first)
    #expect(notFound["id"] as? String == entry)
    #expect(notFound["state"] as? String == "mayHaveBeenSent")
    let check = try #require(notFound["sentCopyCheck"] as? [String: Any])
    #expect(check["found"] as? Bool == false)
    #expect(check["checkedAt"] is String)
    let text = await rig.run(["outbox", "list"])
    #expect(
      text.output.contains(
        "No copy with its Message-ID was in the account's Sent mailbox when last checked ("),
      "\(text.output)")
    #expect(
      text.output.contains(
        "That does not show it was not sent: the provider may file it later."))

    var header = FakeMailServer.sampleHeader(90)
    header.messageIDHeader = messageID
    rig.alice.append(header, to: "Sent")
    _ = await rig.run(["sync"])
    let found = try #require(try await rig.outboxMessages(alice).first)
    #expect(found["state"] as? String == "mayHaveBeenSent")
    #expect((found["sentCopyCheck"] as? [String: Any])?["found"] as? Bool == true)
    let foundText = await rig.run(["outbox", "list"])
    #expect(
      foundText.output.contains(
        "A copy with its Message-ID was in the account's Sent mailbox (seen "),
      "\(foundText.output)")
    #expect(foundText.output.contains("it most likely went out."))
    #expect(rig.alice.submissions.count == 1)

    let fromBobListed = try #require(try await rig.outboxMessages(bob).first)
    #expect(fromBobListed["id"] as? String == bobs)
    #expect(fromBobListed["state"] as? String == "mayHaveBeenSent")
    #expect(fromBobListed["sentCopyCheck"] == nil)
  }

  @Test func retrySendsEveryAccountsWaitingMessages() async throws {
    let rig = try await SendingRig()
    _ = try await waiting(rig, subject: "One")
    _ = try await waiting(rig, subject: "Two")

    let retry = await rig.run(["outbox", "retry", "--json"])
    #expect(retry.status == 0, "\(retry.errors)")
    let document = try json(retry.output)
    let messages = try #require(document["messages"] as? [[String: Any]])
    #expect(messages.map { $0["result"] as? String } == ["sent", "sent"])
    #expect(document["interrupted"] as? Bool == false)
    #expect(rig.alice.acceptedSubmissions.count == 2)
    #expect(try await rig.outboxMessages(alice).isEmpty)

    let nothing = await rig.run(["outbox", "retry"])
    #expect(nothing.status == 0)
    #expect(nothing.output == "Nothing to send.\n", "\(nothing.output)")
  }

  @Test func aSentCopyTheServerRefusedIsKeptTriedAgainOrDiscarded() async throws {
    let rig = try await SendingRig()
    let quota = MailProviderError(
      .permanent, "NO [OVERQUOTA] Quota exceeded", sessionEnded: false)
    rig.alice.failNext(.appendMessage, with: quota)
    let sent = await rig.send(subject: "Kept")
    #expect(sent.status == 0, "\(sent.errors)")
    #expect(try json(sent.output)["result"] as? String == "sent")

    let outbox = try #require(try await rig.outbox(alice))
    let copies = try #require(outbox["keptSentCopies"] as? [[String: Any]])
    #expect(copies.map { $0["subject"] as? String } == ["Kept"])
    #expect(copies.first?["reason"] as? String == "refused")
    let copy = try #require(copies.first?["id"] as? String)
    let status = try await rig.statusOutbox(alice)
    #expect((status["keptSentCopies"] as? [Any])?.count == 1)
    let text = await rig.run(["status"])
    #expect(text.output.contains("1 Sent copy kept on this device only"), "\(text.output)")
    #expect(text.output.contains("outbox retry-copy \(copy)"))

    let retried = await rig.run(["outbox", "retry-copy", copy, "--json"])
    #expect(retried.status == 0, "\(retried.errors)")
    #expect(try json(retried.output)["copy"] as? String == copy)
    #expect(rig.count(rig.alice) == 1)
    #expect((try await rig.outbox(alice)?["keptSentCopies"] as? [Any])?.isEmpty != false)

    rig.alice.failNext(.appendMessage, with: quota)
    _ = await rig.send(subject: "Dropped")
    let dropped = try #require(
      (try await rig.outbox(alice)?["keptSentCopies"] as? [[String: Any]])?.first?["id"]
        as? String)
    let discarded = await rig.run(["outbox", "discard-copy", dropped])
    #expect(discarded.status == 0, "\(discarded.errors)")
    #expect(discarded.output.hasPrefix("Discarded Sent copy \(dropped)"))
    #expect(rig.count(rig.alice) == 1)
  }

  // MARK: drafts

  @Test func aReturnedDraftIsListedShownAndDiscarded() async throws {
    let rig = try await SendingRig()
    let none = await rig.run(["drafts", "list"])
    #expect(none.output == "No drafts.\n", "\(none.output)")

    let draft = try await returned(rig)
    let listed = try #require(try await rig.drafts(alice).first)
    #expect(listed["id"] as? String == draft)
    #expect(listed["subject"] as? String == "Hello")
    let back = try #require(listed["returned"] as? [String: Any])
    #expect(back["refusedAddress"] as? String == "nosuch@example.test")
    #expect((back["error"] as? [String: Any])?["code"] as? String == "recipientRefused")
    #expect(listed["text"] == nil)

    let text = await rig.run(["drafts", "list"])
    #expect(text.output.contains(draft))
    #expect(text.output.contains("nosuch@example.test"))

    let shown = await rig.run(["drafts", "show", draft])
    #expect(shown.status == 0, "\(shown.errors)")
    #expect(shown.output.contains("Refused:  nosuch@example.test"), "\(shown.output)")
    #expect(shown.output.contains("Hello Nobody."))
    let shownJSON = await rig.run(["drafts", "show", draft, "--json"])
    let info = try #require(try json(shownJSON.output)["draft"] as? [String: Any])
    #expect((info["text"] as? String)?.contains("Hello Nobody.") == true)

    let status = try await rig.statusOutbox(alice)
    #expect((status["returned"] as? [Any])?.count == 1)
    let statusText = await rig.run(["status"])
    #expect(statusText.output.contains("1 returned as a draft"), "\(statusText.output)")
    #expect(statusText.output.contains("drafts show \(draft)"))

    let discarded = await rig.run(["drafts", "discard", draft, "--json"])
    #expect(discarded.status == 0, "\(discarded.errors)")
    #expect(try json(discarded.output)["discarded"] as? String == draft)
    #expect(try await rig.drafts(alice).isEmpty)
    let gone = await rig.run(["drafts", "show", draft, "--json"])
    #expect(gone.status == 1)
    #expect(try errorCode(gone) == "notFound")
  }

  @Test func aReturnedMessageThatCannotBeReadNeverHidesItsDraft() async throws {
    let rig = try await SendingRig()
    let draft = try await returned(rig)
    // The message as it was written is lost.
    let files = FileManager.default.enumerator(
      at: rig.harness.dataDirectory, includingPropertiesForKeys: nil)
    var removed = 0
    while let file = files?.nextObject() as? URL {
      guard file.pathExtension == "outgoing" else { continue }
      try FileManager.default.removeItem(at: file)
      removed += 1
    }
    try #require(removed > 0)

    let status = await rig.run(["status", "--json"])
    #expect(status.status == 0, "\(status.errors)")
    #expect((try await rig.statusOutbox(alice)["returned"] as? [Any])?.count == 1)
    let statusText = await rig.run(["status"])
    #expect(statusText.status == 0, "\(statusText.errors)")
    #expect(statusText.output.contains("1 returned as a draft"), "\(statusText.output)")

    let listed = try #require(try await rig.drafts(alice).first)
    #expect(listed["id"] as? String == draft)
    #expect(listed["subject"] as? String == "Hello")
    #expect(
      (listed["to"] as? [[String: Any]])?.first?["address"] as? String == "nosuch@example.test")
    #expect(listed["returned"] != nil)
    let listText = await rig.run(["drafts", "list"])
    #expect(listText.status == 0, "\(listText.errors)")
    #expect(listText.output.contains(draft))

    let shown = await rig.run(["drafts", "show", draft, "--json"])
    #expect(shown.status == 1, "\(shown.output)\(shown.errors)")
    let info = try #require(try json(shown.output)["draft"] as? [String: Any])
    #expect(info["messageUnreadable"] as? Bool == true)
    #expect(info["subject"] as? String == "Hello")
    #expect(info["text"] == nil)
    let shownText = await rig.run(["drafts", "show", draft])
    #expect(shownText.status == 1)
    #expect(shownText.output.contains("Refused:  nosuch@example.test"), "\(shownText.output)")
    #expect(shownText.output.contains("cannot be read"), "\(shownText.output)")

    // It can still be discarded.
    let discarded = await rig.run(["drafts", "discard", draft])
    #expect(discarded.status == 0, "\(discarded.errors)")
    #expect(try await rig.drafts(alice).isEmpty)
  }

  @Test func aDraftIsSent() async throws {
    let rig = try await SendingRig()
    let entry = try await waiting(rig)
    let back = await rig.run(["outbox", "return", entry, "--json"])
    let draft = try #require(try json(back.output)["draft"] as? String)

    let sent = await rig.run(["drafts", "send", draft, "--json"])
    #expect(sent.status == 0, "\(sent.errors)")
    #expect(try json(sent.output)["result"] as? String == "sent")
    #expect(rig.alice.acceptedSubmissions.count == 1)
    #expect(try await rig.drafts(alice).isEmpty)
    #expect(try await rig.outboxMessages(alice).isEmpty)
  }

  // MARK: status

  @Test func statusShowsEachAccountsOutboxWithoutASync() async throws {
    let rig = try await SendingRig()
    let quiet = await rig.run(["status"])
    #expect(!quiet.output.contains("outbox:"), "\(quiet.output)")
    #expect((try await rig.statusOutbox(bob)["waiting"] as? [Any])?.isEmpty == true)

    _ = try await waiting(rig)
    rig.alice.scriptSubmissionNext(.mayHaveBeenAccepted(SendingRig.lost))
    _ = await rig.send(subject: "Maybe")
    let calls = rig.alice.calls.count

    let outbox = try await rig.statusOutbox(alice)
    let waiting = try #require(outbox["waiting"] as? [[String: Any]])
    #expect(waiting.map { $0["subject"] as? String } == ["Hello"])
    #expect((waiting.first?["error"] as? [String: Any])?["code"] as? String == "network")
    #expect((outbox["mayHaveBeenSent"] as? [[String: Any]])?.count == 1)
    #expect((outbox["queued"] as? [Any])?.isEmpty == true)
    #expect(outbox["hold"] == nil)

    let text = await rig.run(["status"])
    #expect(
      text.output.contains("alice@example.test: outbox: 1 waiting, 1 may have been sent."),
      "\(text.output)")
    #expect(text.output.contains("outbox mark-sent"))
    #expect(!text.output.contains("bob@example.test: outbox"))
    // Status reads; it does not send.
    #expect(rig.alice.calls.count == calls)
  }

  // MARK: The hold

  @Test func syncReleasesTheHoldOnlyWhenItNamesTheAccount() async throws {
    let rig = try await SendingRig()
    let entry = try await held(rig)
    let outbox = try await rig.statusOutbox(alice)
    #expect(
      ((outbox["hold"] as? [String: Any])?["error"] as? [String: Any])?["code"] as? String
        == "authenticationRejected")
    let text = await rig.run(["status"])
    #expect(text.output.contains("Sending is held since"), "\(text.output)")

    // A sync of every account leaves the hold.
    let sync = await rig.run(["sync"])
    #expect(sync.status == 0, "\(sync.errors)")
    #expect(rig.alice.submissions.count == 1)
    #expect(try await rig.outboxMessages(alice).map { $0["id"] as? String } == [entry])

    // A sync of Alice's account releases it and sends; Bob's sync does not touch Alice's.
    let bobSync = await rig.run(["sync", "--account", bob])
    #expect(bobSync.status == 0)
    #expect(rig.alice.submissions.count == 1)
    let aliceSync = await rig.run(["sync", "--account", alice])
    #expect(aliceSync.status == 0, "\(aliceSync.errors)")
    #expect(aliceSync.errors.contains("released"), "\(aliceSync.errors)")
    #expect(rig.alice.acceptedSubmissions.count == 1)
    #expect(try await rig.outboxMessages(alice).isEmpty)
    #expect(try await rig.statusOutbox(alice)["hold"] == nil)
  }

  @Test func whileAnotherProcessSyncsRetryReleasesTheHoldThatSyncCannot() async throws {
    let rig = try await SendingRig()
    let entry = try await held(rig)
    let lock = try DataDirectoryLock(directory: rig.harness.dataDirectory)

    // Another process holds the data directory: `sync --account` fails at once with `busy`,
    // and the hold stays.
    let sync = await rig.run(["sync", "--account", alice, "--json"])
    #expect(sync.status != 0)
    #expect(try errorCode(sync) == "busy", "\(sync.errors)")
    #expect(try await rig.statusOutbox(alice)["hold"] != nil)

    // `outbox retry --account` releases it, and leaves the message to the syncing process.
    let running = Task { await rig.run(["outbox", "retry", "--account", alice, "--json"]) }
    await rig.harness.clock.waitForSleepers(1)
    rig.harness.clock.advance(by: .seconds(3))
    let retry = await running.value
    #expect(retry.status == 0, "\(retry.output)\(retry.errors)")
    let messages = try #require(try json(retry.output)["messages"] as? [[String: Any]])
    #expect(messages.map { $0["result"] as? String } == ["leftForSyncingProcess"])
    #expect(messages.first?["entry"] as? String == entry)
    #expect(try await rig.statusOutbox(alice)["hold"] == nil)
    #expect(rig.alice.submissions.count == 1)

    // Once the other process is done, a sync sends it.
    lock.release()
    let next = await rig.run(["sync"])
    #expect(next.status == 0, "\(next.errors)")
    #expect(rig.alice.acceptedSubmissions.count == 1)
    #expect(try await rig.outboxMessages(alice).isEmpty)
  }

  @Test func retryReleasesTheHoldOfTheAccountItNames() async throws {
    let rig = try await SendingRig()
    _ = try await held(rig)

    let retry = await rig.run(["outbox", "retry", "--account", alice, "--json"])
    #expect(retry.status == 0, "\(retry.errors)")
    let messages = try #require(try json(retry.output)["messages"] as? [[String: Any]])
    #expect(messages.map { $0["result"] as? String } == ["sent"])
    #expect(rig.alice.acceptedSubmissions.count == 1)

    // Rejected again: held again, status 2.
    _ = try await held(rig)
    rig.alice.scriptSubmissionNext(.notSent(SendingRig.rejected))
    let again = await rig.run(["outbox", "retry", "--account", alice])
    #expect(again.status == 2, "\(again.output)")
    #expect(again.output.contains("held"))
  }

  // MARK: Sent settings

  @Test func theSentSettingsAreListedAndSet() async throws {
    let rig = try await SendingRig()
    var sent = try await rig.sentSettings(alice)
    #expect(sent["mailbox"] as? String == "Sent")
    #expect(sent["mailboxFrom"] as? String == "server")
    #expect(sent["copies"] as? String == "append")
    #expect(sent["copiesDefault"] as? Bool == true)
    let list = await rig.run(["account", "list"])
    #expect(list.output.contains("SENT COPIES"), "\(list.output)")
    #expect(list.output.contains("append to Sent"))

    let none = await rig.run(["account", "set-sent", alice, "--copies", "none"])
    #expect(none.status == 0, "\(none.errors)")
    #expect(none.output.contains("no copy"), "\(none.output)")
    sent = try await rig.sentSettings(alice)
    #expect(sent["copies"] as? String == "none")
    #expect(sent["copiesDefault"] as? Bool == false)
    #expect(try await rig.sentSettings(bob)["copies"] as? String == "append")
    _ = await rig.send()
    #expect(rig.count(rig.alice) == 0)

    let back = await rig.run(["account", "set-sent", alice, "--copies", "default", "--json"])
    #expect(back.status == 0, "\(back.errors)")
    let account = try #require(try json(back.output)["account"] as? [String: Any])
    #expect((account["sent"] as? [String: Any])?["copiesDefault"] as? Bool == true)

    for wrong in [[String](), ["--copies", "sometimes"], ["--mailbox", "A", "--default-mailbox"]] {
      let refused = await rig.run(["account", "set-sent", alice] + wrong)
      #expect(refused.status == 64, "\(wrong)")
    }
    let unknown = await rig.run(["account", "set-sent", alice, "--mailbox", "Nowhere", "--json"])
    #expect(unknown.status == 1)
    #expect(try errorCode(unknown) == "notFound")
  }

  @Test func copiesThatWaitedForASentMailboxAreFiledInTheOneChosen() async throws {
    let rig = try await SendingRig(
      aliceMailboxes: FakeMailServer.standardMailboxes.filter { $0.descriptor.path != "Sent" })
    var sent = try await rig.sentSettings(alice)
    #expect(sent["mailbox"] == nil)
    #expect(sent["copies"] as? String == "append")

    let result = await rig.send()
    #expect(result.status == 0, "\(result.errors)")
    #expect(try await rig.statusOutbox(alice)["sentCopiesWaiting"] as? Int == 1)
    let text = await rig.run(["status"])
    #expect(text.output.contains("1 sent, waiting for a Sent mailbox"), "\(text.output)")

    let chosen = await rig.run(["account", "set-sent", alice, "--mailbox", "Archive"])
    #expect(chosen.status == 0, "\(chosen.errors)")
    #expect(rig.count(rig.alice, in: "Archive") == 1)
    sent = try await rig.sentSettings(alice)
    #expect(sent["mailbox"] as? String == "Archive")
    #expect(sent["mailboxFrom"] as? String == "chosen")
    #expect(try await rig.statusOutbox(alice)["sentCopiesWaiting"] as? Int == 0)
    let list = await rig.run(["account", "list"])
    #expect(list.output.contains("append to Archive (chosen)"), "\(list.output)")
  }

  // MARK: Removing an account

  @Test func anAccountWithUnsentMailIsRemovedOnlyWithTheFlag() async throws {
    let rig = try await SendingRig()
    _ = try await waiting(rig)

    let refused = await rig.run(["account", "remove", alice, "--yes", "--json"])
    #expect(refused.status == 1)
    #expect(try errorCode(refused) == "unsentMail")
    let listed = await rig.run(["account", "list", "--json"])
    #expect((try json(listed.output)["accounts"] as? [Any])?.count == 2)

    let removed = await rig.run(
      ["account", "remove", alice, "--yes", "--discard-unsent", "--json"])
    #expect(removed.status == 0, "\(removed.errors)")
    #expect(try json(removed.output)["discardedUnsent"] as? Int == 1)

    // An account with nothing unsent goes without the flag.
    let bobRemoved = await rig.run(["account", "remove", bob, "--yes"])
    #expect(bobRemoved.status == 0, "\(bobRemoved.errors)")
    #expect(bobRemoved.output == "Removed bob@example.test.\n")
  }
}
