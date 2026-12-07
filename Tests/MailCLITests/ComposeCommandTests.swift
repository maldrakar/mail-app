import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Synchronization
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
    // Every entry must be one address: none is left out.
    ["--to", "bob@example.test, carol@example.test dave@example.test"],
    ["--to", "bob@example.test, Carol Smith"],
    ["--to", "bob@example.test, Carol <>"],
    ["--cc", "Friends: carol@example.test, dave@example.test;", "--to", "bob@example.test"],
    ["--to", "Bob <bob@example.test> carol@example.test"],
    ["--to", "\"Bob <bob@example.test>"],
    ["--to", "Bob <bob@example.test"],
    ["--to", ","],
    ["--to", "bob@"],
    ["--to", "@example.test"],
    ["--bcc", "bob@exa mple.test", "--to", "bob@example.test"],
    // Never rewritten into another address (by quoting its local part).
    ["--to", "bob@@example.test"],
    ["--to", "<bob@example.test, carol@example.test>"],
    ["--to", ".bob@example.test"],
    ["--cc", "Bob <@x:bob@example.test>", "--to", "carol@example.test"],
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
    // The line says who sends it, true also of a sync that holds the account's sign-in for the
    // user (its last look then sends nothing of it).
    let text = Task {
      await rig.run(["send", "--from", alice, "--to", bob, "--subject", "Two"], stdin: "x\n")
    }
    await rig.harness.clock.waitForSleepers(1)
    rig.harness.clock.advance(by: .seconds(3))
    let line = await text.value
    lock.release()

    #expect(result.status == 0, "\(result.errors)")
    let document = try json(result.output)
    #expect(document["result"] as? String == "leftForSyncingProcess")
    #expect(document["state"] as? String == "queued")
    #expect(line.status == 0, "\(line.errors)")
    #expect(
      line.output.contains(
        "not sent yet: another mail-app process holds this data directory now. A `mail-app "
          + "sync` that is running sends it, though maybe not while this account needs attention "
          + "there (a rejected password, say); otherwise the next `mail-app sync` or send does."),
      "\(line.output)")
    #expect(rig.alice.submissions.isEmpty)

    // The next sync sends them.
    let sync = await rig.run(["sync"])
    #expect(sync.status == 0, "\(sync.errors)")
    #expect(rig.alice.acceptedSubmissions.count == 2)
    #expect(try await rig.outboxMessages(alice).isEmpty)
  }

  /// A message left for another process while its account's sending is held: no sync sends it
  /// until the user acts, and the line says so and how, rather than that a sync will.
  @Test func aMessageLeftForAnotherProcessWhileItsAccountIsHeldSaysWhatToDo() async throws {
    let rig = try await SendingRig()
    rig.alice.scriptSubmissionNext(.notSent(SendingRig.rejected))
    #expect(await rig.send().status == 2)
    let lock = try DataDirectoryLock(directory: rig.harness.dataDirectory)
    let running = Task {
      await rig.run(["send", "--from", alice, "--to", bob, "--subject", "Two"], stdin: "x\n")
    }
    await rig.harness.clock.waitForSleepers(1)
    rig.harness.clock.advance(by: .seconds(3))
    let result = await running.value

    #expect(result.status == 0, "\(result.errors)")
    #expect(result.output.contains("not sent: another"), "\(result.output)")
    #expect(result.output.contains("sending from this account waits for you"))
    #expect(
      result.output.contains(
        "Once that process has ended (stop a `mail-app sync --watch`), fix it with `mail-app "
          + "account set-outgoing alice@example.test`, then send with `mail-app outbox retry "
          + "--account alice@example.test`."), "\(result.output)")
    #expect(
      result.output.contains(
        "If nothing needs fixing, `mail-app outbox retry --account alice@example.test` releases "
          + "the hold now"))
    #expect(!result.output.contains("A `mail-app sync` that is running sends it"))
    #expect(rig.alice.submissions.count == 1)

    // What the line says holds while the other process does: fixing the outgoing server waits
    // for it, and `outbox retry --account` releases the hold and leaves the message to it.
    let fix = await rig.run(["account", "set-outgoing", "alice@example.test", "--json"])
    #expect((try json(fix.errors)["error"] as? [String: Any])?["code"] as? String == "busy")
    let retrying = Task { await rig.run(["outbox", "retry", "--account", alice, "--json"]) }
    await rig.harness.clock.waitForSleepers(1)
    rig.harness.clock.advance(by: .seconds(3))
    let retried = await retrying.value
    #expect(retried.status == 0, "\(retried.errors)")
    #expect(retried.output.contains("leftForSyncingProcess"), "\(retried.output)")
    #expect(try await rig.outboxMessages(alice).allSatisfy { $0["held"] as? Bool == false })
    #expect(rig.alice.submissions.count == 1)
    lock.release()
  }

  @Test func recipientsAreReadStrictlyAndEachNamedOneGetsTheMessage() async throws {
    let rig = try await SendingRig()
    let refused = await rig.run(
      ["send", "--from", alice, "--to", "bob@example.test, Carol Smith", "--json"], stdin: "x\n")
    #expect(refused.status == 64)
    let error = try #require(try json(refused.errors)["error"] as? [String: Any])
    #expect(error["code"] as? String == "usage")
    let message = try #require(error["message"] as? String)
    #expect(message.contains("--to") && message.contains("Carol Smith"), "\(message)")

    // Quoted commas belong to the name; a trailing comma names nobody.
    let sent = await rig.run(
      [
        "send", "--from", alice, "--to", "\"Smith, Carol\" <carol@example.test>, bob@example.test,",
        "--cc", #""Dave \"D\" Jones" <dave@example.test>"#, "--subject", "Names",
      ], stdin: "x\n")
    #expect(sent.status == 0, "\(sent.output)\(sent.errors)")
    #expect(
      Set(rig.alice.acceptedSubmissions.last?.envelope.recipients ?? [])
        == ["carol@example.test", "bob@example.test", "dave@example.test"])
    let text = try #require(acceptedTexts(rig.alice).last)
    #expect(text.contains("Smith, Carol"), "\(text)")

    let parsed = try Recipients.parse(
      ["\"Smith, Carol\" <carol@example.test>, bob@example.test,", "Dave <dave@example.test>"],
      option: "--to")
    #expect(
      parsed.map(\.address) == ["carol@example.test", "bob@example.test", "dave@example.test"])
    #expect(parsed.map(\.name) == ["Smith, Carol", nil, "Dave"])
    let escaped = try Recipients.parse([#""Dave \"D\" Jones" <dave@example.test>"#], option: "--cc")
    #expect(escaped.first?.name == "Dave \"D\" Jones")

    // Taken exactly as typed.
    for typed in [
      #""bob smith"@example.test"#, #""bob..smith"@example.test"#, "bob+tag@example.test",
      "jörg@bücher.example", "bob@-example.test", "bob@ex_ample.test",
    ] {
      #expect(try Recipients.parse([typed], option: "--to").map(\.address) == [typed])
    }
    #expect(
      try Recipients.parse(["<bob@example.test>"], option: "--to").map(\.address)
        == ["bob@example.test"])
  }

  /// An address that would have to be rewritten into another to be written is refused, with
  /// the option and the entry named: never sent to an address the user did not type.
  @Test(arguments: [
    "bob@@example.test", "<bob@example.test, carol@example.test>", ".bob@example.test",
    "Bob <@x:bob@example.test>",
  ])
  func anAddressIsNeverRewrittenIntoAnother(typed: String) throws {
    #expect {
      try Recipients.parse([typed], option: "--cc")
    } throws: { error in
      guard let error = error as? CLIError else { return false }
      return error.code == .usage && error.message.raw.contains("--cc")
        && error.message.raw.contains(typed)
    }
  }

  @Test func textThatIsNotUTF8IsRefusedBeforeAnythingIsRecorded() async throws {
    let rig = try await SendingRig()
    let result = await rig.harness.run(
      ["send", "--from", alice, "--to", bob, "--subject", "Bytes", "--json"],
      stdinBytes: Data([0x48, 0x69, 0xFF, 0xFE, 0x0A]))
    #expect(result.status == 64, "\(result.output)\(result.errors)")
    #expect(try errorCode(result) == "usage")
    #expect(result.errors.contains("standard input is not UTF-8"), "\(result.errors)")

    let body = rig.harness.directory.appendingPathComponent("latin1.txt")
    try Data([0x63, 0x61, 0x66, 0xE9, 0x0A]).write(to: body)
    let file = await rig.send(extra: ["--body-file", body.path])
    #expect(file.status == 64, "\(file.output)\(file.errors)")

    #expect(rig.alice.submissions.isEmpty)
    #expect(try await rig.outboxMessages(alice).isEmpty)
    #expect(try await rig.drafts(alice).isEmpty)

    // Bytes that are UTF-8 are sent as they are.
    let good = await rig.harness.run(
      ["send", "--from", alice, "--to", bob, "--subject", "Bytes"],
      stdinBytes: Data("Grüße.\n".utf8))
    #expect(good.status == 0, "\(good.errors)")
    #expect(rig.alice.acceptedSubmissions.count == 1)
  }

  // MARK: Interrupted

  /// A context and a compose run of the rig's data directory, to call the run directly.
  private func composeRun(_ rig: SendingRig) async throws -> (ComposeRun, CommandContext) {
    let context = CommandContext(
      environment: rig.harness.environment(output: CapturedOutput(), errors: CapturedOutput()),
      global: try GlobalOptions.parse(["--data-dir", rig.harness.dataDirectory.path]))
    return (try await ComposeRun.prepare(context), context)
  }

  @Test func anInterruptBeforeTheMessageIsQueuedLeavesNothing() async throws {
    let rig = try await SendingRig()
    let (run, context) = try await composeRun(rig)
    let account = try #require(run.accounts.first { $0.emailAddress == alice })
    let engine = run.engine
    let harness = rig.harness
    let id = account.id
    let to = EmailAddress(address: bob)

    await #expect {
      _ = try await run.composing(account, attaching: [], context) {
        try await engine.createDraft(
          for: id, to: [to], cc: [], bcc: [], subject: "Cut", text: "Cut short.")
      } adjust: { _ in
        // The interrupt comes while the draft is made, before it is queued.
        harness.interrupt()
        await suspendUntilCancelled()
        throw CancellationError()
      }
    } throws: { error in
      guard let error = error as? CLIError else { return false }
      return error.code == .interrupted
        && error.message.raw.contains("before the message was queued: nothing was sent")
    }
    #expect(try await rig.drafts(alice).isEmpty)
    #expect(try await rig.outboxMessages(alice).isEmpty)
    #expect(rig.alice.submissions.isEmpty)
  }

  @Test func aStepThatFailsAfterTheDraftIsMadeLeavesNoDraft() async throws {
    let rig = try await SendingRig()
    let (run, context) = try await composeRun(rig)
    let account = try #require(run.accounts.first { $0.emailAddress == alice })
    let engine = run.engine
    let original = try #require(ShowCommand.reference(try await rig.messageID(alice)))

    await #expect {
      _ = try await run.composing(account, attaching: [], context) {
        try await engine.createReply(to: original)
      } adjust: { _ in
        throw CLIError(.failed, "The step failed.")
      }
    } throws: { error in
      (error as? CLIError)?.code == .failed
    }
    #expect(try await rig.drafts(alice).isEmpty)
    #expect(rig.alice.submissions.isEmpty)
  }

  /// An interrupted send whose store could not tell whether its draft was queued says only
  /// that: not that the message was queued, and how to find out from the drafts first.
  @Test func anInterruptWhoseQueueingCannotBeToldSaysSo() async throws {
    let rig = try await SendingRig()
    let (run, _) = try await composeRun(rig)
    let account = try #require(run.accounts.first { $0.emailAddress == alice })
    let draft = try await run.engine.createDraft(
      for: account.id, to: [EmailAddress(address: bob)], cc: [], bcc: [], subject: "Cut",
      text: "Cut short.")

    for (queued, asJSON) in [(nil, false), (nil, true), (true, false), (true, true)]
      as [(Bool?, Bool)]
    {
      let progress = SendProgress()
      progress.made(draft)
      progress.settled(queued: queued)
      let output = CapturedOutput()
      var arguments = ["--data-dir", rig.harness.dataDirectory.path]
      if asJSON { arguments.append("--json") }
      let context = CommandContext(
        environment: rig.harness.environment(output: output, errors: CapturedOutput()),
        global: try GlobalOptions.parse(arguments))

      let status = try await run.afterInterrupt(of: account, progress, context, keepsDraft: true)

      #expect(status == 130)
      if asJSON {
        let document = try json(output.text)
        #expect(document["result"] as? String == "unknown")
        let message = try #require((document["error"] as? [String: Any])?["message"] as? String)
        #expect(message.contains("after it was queued") == (queued == true), "\(message)")
        #expect(message.contains("whether it was queued") == (queued == nil), "\(message)")
      } else {
        let text = output.text
        #expect(text.contains("interrupted after the message was queued") == (queued == true))
        #expect(text.contains("whether the message was queued") == (queued == nil), "\(text)")
        #expect(text.contains("drafts list"), "\(text)")
      }
    }
  }

  @Test func anInterruptedSendLeavesTheMessageInTheOutbox() async throws {
    let rig = try await SendingRig()
    rig.alice.hangNext(.submit)
    let running = Task { await rig.send() }
    await rig.alice.waitForHangingCalls(1)
    rig.harness.interrupt()
    let result = await running.value

    // Cut short before the server was given the whole message: not sent, and said so.
    #expect(result.status == 130, "\(result.output)\(result.errors)")
    let document = try json(result.output)
    #expect(document["result"] as? String == "beingSent", "\(document)")
    #expect(document["state"] as? String == "sending")
    #expect(document["interrupted"] as? Bool == true)
    #expect((document["error"] as? [String: Any])?["code"] as? String == "interrupted")
    let entry = try #require(document["entry"] as? String)
    let left = try await rig.outboxMessages(alice)
    #expect(left.map { $0["state"] as? String } == ["sending"])
    #expect(left.first?["id"] as? String == entry)
    #expect(rig.alice.acceptedSubmissions.isEmpty)
    // Until a sync settles it, it cannot be sent again or discarded.
    for action in ["send-again", "discard"] {
      let refused = await rig.run(["outbox", action, entry, "--json"])
      #expect(refused.status == 1, "\(action)")
      #expect(try errorCode(refused) == "notAllowed", "\(action)")
    }

    // In words.
    rig.alice.hangNext(.submit)
    let words = Task {
      await rig.run(["send", "--from", alice, "--to", bob, "--subject", "Two"], stdin: "x\n")
    }
    await rig.alice.waitForHangingCalls(1)
    rig.harness.interrupt()
    let text = await words.value
    #expect(text.status == 130)
    // (The first message, settled, is tried first: this one is cut short while it waits.)
    #expect(text.output.contains("in the outbox as message"), "\(text.output)")
    #expect(text.output.contains("not sent"), "\(text.output)")

    // The next sync sends them.
    let sync = await rig.run(["sync"])
    #expect(sync.status == 0, "\(sync.errors)")
    #expect(rig.alice.acceptedSubmissions.count == 2)
    #expect(try await rig.outboxMessages(alice).isEmpty)
  }

  @Test func anInterruptAfterTheServerAcceptedTheMessageSaysItWasSent() async throws {
    let rig = try await SendingRig()
    rig.alice.hangNext(.appendMessage)
    let running = Task { await rig.send() }
    await rig.alice.waitForHangingCalls(1)
    rig.harness.interrupt()
    let result = await running.value

    #expect(result.status == 0, "\(result.output)\(result.errors)")
    let document = try json(result.output)
    #expect(document["result"] as? String == "sent", "\(document)")
    #expect(document["interrupted"] as? Bool == true)
    #expect(document["error"] == nil)
    #expect(rig.alice.acceptedSubmissions.count == 1)
    #expect(try await rig.outboxMessages(alice).isEmpty)

    // In words: sent, and nothing suggests it was not.
    rig.alice.hangNext(.appendMessage)
    let words = Task {
      await rig.run(["send", "--from", alice, "--to", bob, "--subject", "Two"], stdin: "x\n")
    }
    await rig.alice.waitForHangingCalls(1)
    rig.harness.interrupt()
    let text = await words.value
    #expect(text.status == 0, "\(text.output)\(text.errors)")
    #expect(text.output.hasPrefix("alice@example.test: sent"), "\(text.output)")
    #expect(!text.output.contains("not sent") && !text.errors.contains("not sent"))
    #expect(rig.alice.acceptedSubmissions.count == 2)

    // Syncs file the Sent copies (the first looks for those whose append was cut short, a
    // later one appends them), once each, and send nothing again.
    for _ in 0..<3 {
      let sync = await rig.run(["sync"])
      #expect(sync.status == 0, "\(sync.errors)")
    }
    #expect(rig.count(rig.alice) == 2)
    #expect(rig.alice.acceptedSubmissions.count == 2)
    #expect(try await rig.outboxMessages(alice).isEmpty)
  }

  /// Another process queues a message with the same subject while this one's send hangs after
  /// the server accepted it: the interrupted send reports its own message (sent), never the
  /// other one (queued).
  @Test func anInterruptedSendReportsItsOwnMessageNotOneWithTheSameSubject() async throws {
    let rig = try await SendingRig()
    rig.alice.hangNext(.appendMessage)
    let first = Task { await rig.send(to: bob, subject: "Same") }
    await rig.alice.waitForHangingCalls(1)

    // The other process cannot take the data directory's lock: its message is left queued.
    let second = Task { await rig.send(to: "carol@example.test", subject: "Same") }
    await rig.harness.clock.waitForSleepers(1)
    rig.harness.clock.advance(by: .seconds(3))
    let other = await second.value
    #expect(other.status == 0, "\(other.output)\(other.errors)")
    let otherDocument = try json(other.output)
    #expect(otherDocument["result"] as? String == "leftForSyncingProcess", "\(otherDocument)")
    let otherEntry = try #require(otherDocument["entry"] as? String)
    let otherMessageID = try #require(otherDocument["messageId"] as? String)

    rig.harness.interrupt()
    let result = await first.value
    #expect(result.status == 0, "\(result.output)\(result.errors)")
    let document = try json(result.output)
    #expect(document["result"] as? String == "sent", "\(document)")
    #expect(document["interrupted"] as? Bool == true)
    #expect(document["error"] == nil)
    let entry = try #require(document["entry"] as? String, "\(document)")
    #expect(entry != otherEntry)
    let messageID = try #require(document["messageId"] as? String, "\(document)")
    #expect(messageID != otherMessageID)
    let accepted = try #require(acceptedTexts(rig.alice).first)
    #expect(accepted.contains("Message-ID: \(messageID)"), "\(accepted)")
    #expect(rig.alice.acceptedSubmissions.count == 1)
    // The other message is still queued, for the next sync.
    #expect(try await rig.outboxMessages(alice).map { $0["id"] as? String } == [otherEntry])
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

  @Test func aReplyWithNoRecipientAsksForOneAndLeavesNoDraft() async throws {
    let rig = try await SendingRig()
    let message = """
      From: undisclosed\r
      To: alice@example.test\r
      Subject: No sender\r
      Date: Thu, 28 May 2026 08:02:00 +0000\r
      Message-ID: <\(UUID().uuidString)@example.test>\r
      Content-Type: text/plain; charset=utf-8\r
      \r
      Who sent this?\r

      """
    rig.alice.append(header("No sender", minute: 2), body: Data(message.utf8), to: "INBOX")
    let sync = await rig.run(["sync"])
    try #require(sync.status == 0, "\(sync.errors)")
    let id = try await rig.messageID(alice, subject: "No sender")

    let reply = await rig.run(["reply", id, "--json"], stdin: "Thanks.\n")
    #expect(reply.status == 64, "\(reply.output)\(reply.errors)")
    #expect(try errorCode(reply) == "noRecipients")
    #expect(reply.errors.contains("--to"), "\(reply.errors)")
    #expect(try await rig.drafts(alice).isEmpty)
    #expect(try await rig.outboxMessages(alice).isEmpty)
    #expect(rig.alice.submissions.isEmpty)

    // With one it is sent.
    let given = await rig.run(["reply", id, "--to", "carol@example.test"], stdin: "Thanks.\n")
    #expect(given.status == 0, "\(given.errors)")
    #expect(rig.alice.acceptedSubmissions.last?.envelope.recipients == ["carol@example.test"])
    #expect(try await rig.drafts(alice).isEmpty)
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

  /// A reply or forward is sent from the account that holds the original (0026): `--from`,
  /// even naming that account, is a usage error that says so, and nothing is recorded or sent.
  @Test(arguments: [
    ["reply"], ["reply", "--all"], ["forward", "--to", "carol@example.test"],
  ])
  func aReplyOrForwardTakesNoOtherAccount(command: [String]) async throws {
    let rig = try await SendingRig()
    let id = try await rig.messageID(alice)
    for from in [bob, alice] {
      let result = await rig.run(command + [id, "--from", from, "--json"], stdin: "Hi.\n")
      #expect(result.status == 64, "\(result.output)\(result.errors)")
      #expect(try errorCode(result) == "usage")
      #expect(
        result.errors.contains("is sent from the account that holds the original message"),
        "\(result.errors)")
    }
    let human = await rig.run(command + [id, "--from", bob], stdin: "Hi.\n")
    #expect(human.status == 64)
    #expect(human.errors.contains("--from cannot be given"), "\(human.errors)")
    #expect(rig.alice.submissions.isEmpty && rig.bob.submissions.isEmpty)
    for email in [alice, bob] {
      #expect(try await rig.drafts(email).isEmpty)
      #expect(try await rig.outboxMessages(email).isEmpty)
    }
  }

  @Test func anUnknownMessageIsNotFound() async throws {
    let rig = try await SendingRig()
    let reply = await rig.run(["reply", "999999", "--json"], stdin: "x\n")
    #expect(reply.status == 1)
    #expect(try errorCode(reply) == "notFound")
  }
}

/// Suspends until the current task is cancelled (at once when it already is), without polling
/// and without waiting for time.
func suspendUntilCancelled() async {
  let state = Mutex<(waiting: CheckedContinuation<Void, Never>?, cancelled: Bool)>((nil, false))
  await withTaskCancellationHandler {
    await withCheckedContinuation { continuation in
      let now = state.withLock { state in
        if !state.cancelled { state.waiting = continuation }
        return state.cancelled
      }
      if now { continuation.resume() }
    }
  } onCancel: {
    let waiting = state.withLock { state in
      state.cancelled = true
      defer { state.waiting = nil }
      return state.waiting
    }
    waiting?.resume()
  }
}
