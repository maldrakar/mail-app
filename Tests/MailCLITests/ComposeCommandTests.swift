import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailCLI

/// `send`, `reply` and `forward`, and what becomes of a message sent: each outcome with its
/// text, its JSON and its exit status (0026).
@Suite(.timeLimit(.minutes(1)))
struct ComposeCommandTests {
  private let alice = SendingRig.alice
  private let bob = SendingRig.bob

  // MARK: send

  @Test func aMessageFromStandardInputIsSentAndFiledInSentOnce() async throws {
    let rig = try await SendingRig()

    let result = await rig.run(
      [
        "send", "--from", alice, "--to", bob, "--cc", "Carol <carol@example.test>", "--subject",
        "Hello",
      ], stdin: "Hello Bob.\nSecond line.\n")
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.output.hasPrefix("alice@example.test: sent <"), "\(result.output)")

    let submissions = rig.alice.acceptedSubmissions
    #expect(submissions.count == 1)
    #expect(
      Set(submissions.first?.envelope.recipients ?? [])
        == ["bob@example.test", "carol@example.test"])
    let text = try #require(acceptedTexts(rig.alice).first)
    #expect(text.contains("Subject: Hello"))
    #expect(text.contains("Second line."))
    // Bob's server sends nothing; Alice's Sent mailbox holds the copy, once.
    #expect(rig.bob.submissions.isEmpty)
    #expect(rig.count(rig.alice) == 1)
    #expect(rig.count(rig.bob) == 0)
    #expect(try await rig.outboxMessages(alice).isEmpty)

    let sent = await rig.send(subject: "Again")
    #expect(sent.status == 0, "\(sent.errors)")
    let document = try json(sent.output)
    #expect(document["result"] as? String == "sent")
    #expect(document["email"] as? String == alice)
    #expect((document["messageId"] as? String)?.hasPrefix("<") == true)
    #expect(document["entry"] == nil)
    #expect(rig.count(rig.alice) == 2)
  }

  @Test func theSenderMustBeNamedWhenThereAreSeveralAccounts() async throws {
    let rig = try await SendingRig()
    let result = await rig.run(
      ["send", "--to", bob, "--subject", "Hi", "--json"], stdin: "Hi\n")
    #expect(result.status == 64)
    #expect(try errorCode(result) == "usage")
    #expect(rig.alice.submissions.isEmpty && rig.bob.submissions.isEmpty)
  }

  @Test(arguments: [
    ["--to", "not an address"],
    ["--to", "bob@example.test\nBcc: eve@example.test"],
    ["--to", ""],
    ["--to", "bob@example.test", "--subject", "Two\nlines"],
    ["--subject", "No recipient"],
  ])
  func badRecipientsAndSubjectsAreRefusedBeforeAnythingIsRecorded(arguments: [String])
    async throws
  {
    let rig = try await SendingRig()
    let result = await rig.run(["send", "--from", alice] + arguments, stdin: "Text\n")
    #expect(result.status == 64, "\(result.output)\(result.errors)")
    #expect(rig.alice.submissions.isEmpty)
    #expect(try await rig.outboxMessages(alice).isEmpty)
    #expect(try await rig.drafts(alice).isEmpty)
  }

  @Test func theBodyComesFromAFileAndAttachmentsFromPaths() async throws {
    let rig = try await SendingRig()
    let body = rig.harness.directory.appendingPathComponent("body.txt")
    try Data("The text from a file.\n".utf8).write(to: body)
    let notes = rig.harness.directory.appendingPathComponent("notes.txt")
    try Data("Some notes.\n".utf8).write(to: notes)

    let result = await rig.send(extra: ["--body-file", body.path, "--attach", notes.path])
    #expect(result.status == 0, "\(result.errors)")
    let text = try #require(acceptedTexts(rig.alice).first)
    #expect(text.contains("The text from a file."))
    #expect(!text.contains("Hello Bob."))
    #expect(text.contains("notes.txt"))

    // A missing attachment stops the send before anything is recorded.
    let missing = await rig.send(
      extra: ["--attach", rig.harness.directory.appendingPathComponent("gone.pdf").path])
    #expect(missing.status == 1)
    #expect(try errorCode(missing) == "notFound")
    #expect(rig.alice.acceptedSubmissions.count == 1)
    #expect(try await rig.outboxMessages(alice).isEmpty)
    #expect(try await rig.drafts(alice).isEmpty)
  }

  // MARK: Outcomes

  @Test func aMessageTheServerDidNotTakeWaitsInTheOutbox() async throws {
    let rig = try await SendingRig()
    rig.alice.scriptSubmissionNext(.notSent(SendingRig.lost))

    let result = await rig.send()
    #expect(result.status == 0, "\(result.errors)")
    let document = try json(result.output)
    #expect(document["result"] as? String == "waiting")
    #expect(document["state"] as? String == "waiting")
    #expect((document["error"] as? [String: Any])?["code"] as? String == "network")
    let entry = try #require(document["entry"] as? String)

    rig.alice.scriptSubmissionNext(.notSent(SendingRig.lost))
    let text = await rig.run(
      ["send", "--from", alice, "--to", bob, "--subject", "Text"], stdin: "x\n")
    #expect(text.status == 0)
    #expect(text.output.contains("not sent yet, waiting in the outbox as message"))
    #expect(text.output.contains("outbox send-again"))

    let messages = try await rig.outboxMessages(alice)
    #expect(messages.map { $0["state"] as? String } == ["waiting", "waiting"])
    #expect(rig.alice.acceptedSubmissions.isEmpty)
    #expect(rig.count(rig.alice) == 0)

    // Sent again by hand.
    let again = await rig.run(["outbox", "send-again", entry, "--json"])
    #expect(again.status == 0, "\(again.errors)")
    #expect(try json(again.output)["result"] as? String == "sent")
    #expect(rig.alice.acceptedSubmissions.count == 1)
    #expect(try await rig.outboxMessages(alice).count == 1)
  }

  @Test func aRejectedPasswordHoldsTheAccountWhileTheOtherSends() async throws {
    let rig = try await SendingRig()
    rig.alice.scriptSubmissionNext(.notSent(SendingRig.rejected))

    let held = await rig.send()
    #expect(held.status == 2, "\(held.output)")
    let document = try json(held.output)
    #expect(document["result"] as? String == "held")
    #expect(
      (document["error"] as? [String: Any])?["code"] as? String == "authenticationRejected")

    // Bob's account sends meanwhile.
    let fromBob = await rig.send(from: bob, to: alice)
    #expect(fromBob.status == 0, "\(fromBob.errors)")
    #expect(try json(fromBob.output)["result"] as? String == "sent")
    #expect(rig.bob.acceptedSubmissions.count == 1)

    // Alice's next message is held too, without a try.
    let text = await rig.run(
      ["send", "--from", alice, "--to", bob, "--subject", "Two"], stdin: "x\n")
    #expect(text.status == 2)
    #expect(text.output.contains("held in the outbox"))
    #expect(text.output.contains("outbox retry --account alice@example.test"))
    #expect(rig.alice.submissions.count == 1)
  }

  @Test func aMessageThatMayHaveBeenSentAsksTheUser() async throws {
    let rig = try await SendingRig()
    rig.alice.scriptSubmissionNext(.mayHaveBeenAccepted(SendingRig.lost))

    let result = await rig.send()
    #expect(result.status == 2)
    let document = try json(result.output)
    #expect(document["result"] as? String == "mayHaveBeenSent")
    #expect(document["state"] as? String == "mayHaveBeenSent")
    #expect((document["error"] as? [String: Any])?["code"] as? String == "network")

    rig.alice.scriptSubmissionNext(.mayHaveBeenAccepted(SendingRig.lost))
    let text = await rig.run(
      ["send", "--from", alice, "--to", bob, "--subject", "Text"], stdin: "x\n")
    #expect(text.status == 2)
    #expect(text.output.contains("may have been sent"))
    #expect(text.output.contains("outbox mark-sent"))
    // Nothing is tried again by itself.
    #expect(rig.alice.submissions.count == 2)
  }

  @Test func aMessageRefusedForGoodComesBackAsADraft() async throws {
    let rig = try await SendingRig()
    rig.alice.scriptSubmissionNext(.notSent(SendingRig.refused))

    let result = await rig.send(to: "nosuch@example.test")
    #expect(result.status == 1)
    let document = try json(result.output)
    #expect(document["result"] as? String == "returned")
    #expect(document["refusedAddress"] as? String == "nosuch@example.test")
    #expect((document["error"] as? [String: Any])?["code"] as? String == "recipientRefused")
    let draft = try #require(document["draft"] as? String)
    #expect(try await rig.outboxMessages(alice).isEmpty)
    #expect(try await rig.drafts(alice).map { $0["id"] as? String } == [draft])

    rig.alice.scriptSubmissionNext(
      .notSent(OutgoingFailure(.tooLarge(limit: 1000), serverText: "552", detail: "too big")))
    let text = await rig.run(
      ["send", "--from", alice, "--to", bob, "--subject", "Big"], stdin: "x\n")
    #expect(text.status == 1)
    #expect(text.output.contains("not sent, returned as draft"))
    #expect(text.output.contains("drafts show"))
  }

  @Test func aSendWhileAnotherProcessHoldsTheDataDirectoryIsLeftForIt() async throws {
    let rig = try await SendingRig()
    let lock = try DataDirectoryLock(directory: rig.harness.dataDirectory)
    let running = Task { await rig.send() }
    await rig.harness.clock.waitForSleepers(1)
    rig.harness.clock.advance(by: .seconds(3))
    let result = await running.value
    lock.release()

    #expect(result.status == 0, "\(result.errors)")
    let document = try json(result.output)
    #expect(document["result"] as? String == "leftForSyncingProcess")
    #expect(document["state"] as? String == "queued")
    #expect(rig.alice.submissions.isEmpty)

    // The next sync sends it.
    let sync = await rig.run(["sync"])
    #expect(sync.status == 0, "\(sync.errors)")
    #expect(rig.alice.acceptedSubmissions.count == 1)
    #expect(try await rig.outboxMessages(alice).isEmpty)
  }

  @Test func anInterruptedSendLeavesTheMessageInTheOutbox() async throws {
    let rig = try await SendingRig()
    rig.alice.hangNext(.submit)
    let running = Task { await rig.send() }
    await rig.alice.waitForHangingCalls(1)
    rig.harness.interrupt()
    let result = await running.value

    #expect(result.status == 130, "\(result.output)\(result.errors)")
    #expect(try errorCode(result) == "interrupted")
    #expect(result.errors.contains("outbox list"), "\(result.errors)")
    let left = try await rig.outboxMessages(alice)
    #expect(left.map { $0["state"] as? String } == ["sending"])
    #expect(rig.alice.acceptedSubmissions.isEmpty)
    // Until a sync settles it, it cannot be sent again or discarded.
    let entry = try #require(left.first?["id"] as? String)
    for action in ["send-again", "discard"] {
      let refused = await rig.run(["outbox", action, entry, "--json"])
      #expect(refused.status == 1, "\(action)")
      #expect(try errorCode(refused) == "notAllowed", "\(action)")
    }

    // The next sync sends it.
    let sync = await rig.run(["sync"])
    #expect(sync.status == 0, "\(sync.errors)")
    #expect(rig.alice.acceptedSubmissions.count == 1)
    #expect(try await rig.outboxMessages(alice).isEmpty)
  }

  // MARK: reply and forward

  @Test func aReplyGoesToTheSenderAndAddedRecipients() async throws {
    let rig = try await SendingRig()
    let id = try await rig.messageID(alice)

    let reply = await rig.run(["reply", id], stdin: "Thanks.\n")
    #expect(reply.status == 0, "\(reply.errors)")
    #expect(reply.output.hasPrefix("alice@example.test: sent <"), "\(reply.output)")
    #expect(rig.alice.acceptedSubmissions.last?.envelope.recipients == ["sender@example.test"])
    let text = try #require(acceptedTexts(rig.alice).last)
    #expect(text.contains("Re: Message 1"))
    #expect(text.contains("Thanks."))

    let all = await rig.run(
      ["reply", id, "--all", "--cc", "carol@example.test", "--json"], stdin: "To all.\n")
    #expect(all.status == 0, "\(all.errors)")
    #expect(try json(all.output)["result"] as? String == "sent")
    #expect(
      Set(rig.alice.acceptedSubmissions.last?.envelope.recipients ?? [])
        == ["sender@example.test", "carol@example.test"])
    // Bob's account sends nothing, and no draft is left.
    #expect(rig.bob.submissions.isEmpty)
    #expect(try await rig.drafts(alice).isEmpty)
    #expect(rig.count(rig.alice) == 2)
  }

  @Test func aForwardNeedsARecipientAndTakesAttachments() async throws {
    let rig = try await SendingRig()
    let id = try await rig.messageID(bob)

    let none = await rig.run(["forward", id], stdin: "x\n")
    #expect(none.status == 64)

    let file = rig.harness.directory.appendingPathComponent("plan.txt")
    try Data("The plan.\n".utf8).write(to: file)
    let forward = await rig.run(
      ["forward", id, "--to", "carol@example.test", "--attach", file.path, "--json"],
      stdin: "Have a look.\n")
    #expect(forward.status == 0, "\(forward.errors)")
    #expect(try json(forward.output)["email"] as? String == bob)
    #expect(rig.bob.acceptedSubmissions.last?.envelope.recipients == ["carol@example.test"])
    let text = try #require(acceptedTexts(rig.bob).last)
    #expect(text.contains("Have a look."))
    #expect(text.contains("plan.txt"))
    #expect(text.contains("Message 1"))
    #expect(rig.alice.submissions.isEmpty)
    #expect(try await rig.drafts(bob).isEmpty)

    // A missing attachment leaves no draft behind.
    let missing = await rig.run(
      ["forward", id, "--to", "carol@example.test", "--attach", "/nonexistent/file", "--json"],
      stdin: "x\n")
    #expect(missing.status == 1)
    #expect(try errorCode(missing) == "notFound")
    #expect(try await rig.drafts(bob).isEmpty)
  }

  @Test func anUnknownMessageIsNotFound() async throws {
    let rig = try await SendingRig()
    let reply = await rig.run(["reply", "999999", "--json"], stdin: "x\n")
    #expect(reply.status == 1)
    #expect(try errorCode(reply) == "notFound")
  }
}
