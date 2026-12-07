import Foundation
import MailEngine
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Observation
import Testing

@testable import MailAppModel

/// Composing and sending in the app: compose windows backed by drafts saved as the user types
/// (on a clock only the test moves) and restored after a relaunch, Send with what the engine
/// refuses, messages that come back, the outbox and its question about a message that may have
/// been sent, the outgoing server in the add-account form, and removing an account with unsent
/// mail. On a store in a temporary data directory (drafts and outgoing messages are files next
/// to the database) and fake servers; sync is not started unless a test says so, so that Send
/// sends in the call, as in a process that does not sync.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ComposeTests {
  private let servers = Servers()
  private static let hosts = ["mail-a.example.test", "mail-b.example.test"]

  /// A model with one account per host, each with its outgoing server (the same fake server)
  /// set in the add-account form.
  private struct Fixture {
    let directory: TemporaryDirectory
    let model: AppModel
    let accounts: [Account]
    let servers: [FakeMailServer]
  }

  private func fixture(
    _ hosts: [String] = [hosts[0]], directory: TemporaryDirectory = TemporaryDirectory(),
    setUp: (FakeMailServer) -> Void = { _ in },
    configure: (inout MailAppEnvironment) -> Void = { _ in }
  ) async throws -> Fixture {
    var environment = servers.environment(.directory(directory.url))
    configure(&environment)
    let model = AppModel(environment: environment)
    await model.open()
    var accounts: [Account] = []
    var added: [FakeMailServer] = []
    for (index, host) in hosts.enumerated() {
      let server = servers.add(host, password: "secret")
      setUp(server)
      added.append(server)
      accounts.append(try await add(model, email: "alice\(index)@example.test", host: host))
    }
    return Fixture(directory: directory, model: model, accounts: accounts, servers: added)
  }

  /// Adds an account at `host` whose outgoing server is the same host, through the form.
  private func add(_ model: AppModel, email: String, host: String) async throws -> Account {
    let form = model.makeAddAccountForm()
    form.emailAddress = email
    form.host = host
    form.password = "secret"
    #expect(form.asksForOutgoingServer)
    form.outgoing.host = host
    await form.submit()
    guard case .added(let account) = form.state else {
      Issue.record("not added: \(form.state)")
      throw CancellationError()
    }
    #expect(account.outgoing.host == host)
    #expect(account.outgoing.port == 465)
    return account
  }

  /// A file of `size` bytes in `directory`.
  private func file(_ name: String, size: Int, in directory: TemporaryDirectory) throws -> URL {
    let folder = directory.url.appendingPathComponent("files", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    try Data((0..<size).map { UInt8(truncatingIfNeeded: $0) }).write(to: url)
    return url
  }

  /// Returns once the window's changes are all saved.
  private func saved(_ composer: ComposeModel) async {
    await until { composer.draftID != nil && !composer.hasUnsavedChanges }
  }

  /// The statement, committed by another connection, after which the store refuses every
  /// change of the draft `id`: a window's next save of it fails while the draft is still there.
  private static func refusingChanges(of id: DraftID) -> String {
    """
    CREATE TRIGGER testRefusesChanges\(id.rawValue) BEFORE UPDATE ON draft
    WHEN OLD.id = \(id.rawValue) BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
    """
  }

  /// The fixture's database file.
  private func databaseFile(_ fixture: Fixture) -> URL {
    fixture.directory.url.appendingPathComponent(MailAppEnvironment.databaseFileName)
  }

  /// Makes every later save of the draft `id` fail (``refusingChanges(of:)``).
  private func refuseChanges(of id: DraftID, _ fixture: Fixture) async throws {
    let holder = try await WriteHolder(databaseFile(fixture))
    await holder.release(committing: Self.refusingChanges(of: id))
  }

  // MARK: Drafts

  @Test func aChangeIsSavedAfterTheAutosaveDelayOnTheClock() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let composer = try #require(model.composeNewMessage())
    #expect(composer.accountID == account)
    #expect(model.composer(composer.id) === composer)

    // The first change makes the draft at once.
    composer.to = "bob@example.test"
    await saved(composer)
    await until { model.drafts[account]?.count == 1 }
    #expect(model.drafts[account]?.first?.content.to.map(\.address) == ["bob@example.test"])

    // Later changes wait for the delay after the last one.
    composer.subject = "Plans"
    composer.text = "Hello"
    #expect(composer.hasUnsavedChanges)
    await servers.clock.waitForSleepers(1)
    #expect(composer.hasUnsavedChanges)
    #expect(model.drafts[account]?.first?.content.text == "")
    servers.clock.advance(by: .seconds(ComposeModel.autosaveDelay))
    await until { model.drafts[account]?.first?.content.text == "Hello" }
    #expect(model.drafts[account]?.first?.content.subject == "Plans")
    await saved(composer)

    // Closing saves at once, without waiting for the delay.
    composer.text = "Hello again"
    await composer.close()
    #expect(composer.state == .finished)
    #expect(model.composer(composer.id) == nil)
    await until { model.drafts[account]?.first?.content.text == "Hello again" }
  }

  @Test func aDraftIsRestoredByAModelRebuiltOverTheSameStore() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let attachment = try file("notes.txt", size: 1_500, in: directory)
    var draftID: DraftID?
    var accountID: AccountID?
    do {
      let fixture = try await fixture(directory: directory)
      let composer = try #require(fixture.model.composeNewMessage())
      composer.to = "Bob <bob@example.test>, carol@example.test"
      composer.cc = "\"Doe, Dan\" <dan@example.test>"
      composer.subject = "Notes"
      composer.text = "See the notes."
      await composer.addAttachments([attachment])
      #expect(composer.attachments.map(\.name) == ["notes.txt"])
      #expect(ComposeModel.size(of: composer.attachments[0]) == "2 KB")
      // The window closes with the app; nothing typed is lost.
      await composer.close()
      draftID = composer.draftID
      accountID = fixture.accounts[0].id
    }
    // The user's file may go: the draft holds a copy.
    try FileManager.default.removeItem(at: attachment)

    let model = AppModel(environment: servers.environment(.directory(directory.url)))
    await model.open()
    let account = try #require(accountID)
    await until { model.drafts[account]?.count == 1 }
    let draft = try #require(model.drafts[account]?.first)
    #expect(draft.id == draftID)
    let composer = try #require(await model.openDraft(draft.id))
    #expect(composer.accountID == account)
    #expect(composer.to == "Bob <bob@example.test>, carol@example.test")
    #expect(composer.cc == "\"Doe, Dan\" <dan@example.test>")
    #expect(composer.subject == "Notes")
    #expect(composer.text == "See the notes.")
    #expect(composer.attachments.map(\.name) == ["notes.txt"])
    #expect(composer.attachments.first?.file.size == 1_500)
    #expect(!composer.hasUnsavedChanges)
    // Opening it again brings the same window forward.
    #expect(await model.openDraft(draft.id) === composer)
  }

  @Test func addressFieldsNameWhatIsNotAnAddressAndSendRefusesIt() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let composer = try #require(fixture.model.composeNewMessage())
    composer.to = "bob@example.test; bob"
    composer.cc = "carol, dan@"
    #expect(composer.problem(for: .to) == "“bob” is not an email address.")
    #expect(composer.problem(for: .cc) == "“carol” and “dan@” are not email addresses.")
    #expect(composer.problem(for: .bcc) == nil)
    await composer.send()
    #expect(composer.state == .editing)
    #expect(composer.failure?.contains("To: “bob” is not an email address.") == true)
    #expect(fixture.servers[0].submissions.isEmpty)

    // A message without any recipient is refused in the engine's words.
    composer.to = ""
    composer.cc = ""
    await composer.send()
    #expect(composer.state == .editing)
    #expect(composer.failure == ComposeError.noRecipients.description)

    let parsed = AddressText("\"Last, First\" <first@example.test>; a@example.test b@example.test")
    #expect(parsed.invalid.isEmpty)
    #expect(
      parsed.addresses == [
        EmailAddress(name: "Last, First", address: "first@example.test"),
        EmailAddress(address: "a@example.test"), EmailAddress(address: "b@example.test"),
      ])
    #expect(
      AddressText.text(parsed.addresses)
        == "\"Last, First\" <first@example.test>, a@example.test, b@example.test")
  }

  // MARK: Sending

  @Test func sendHandsTheMessageOverAndClosesTheWindow() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    composer.subject = "Hi"
    composer.text = "Hello Bob"
    await composer.send()
    #expect(composer.state == .finished)
    #expect(composer.outcome == .sent)
    #expect(model.composer(composer.id) == nil)
    #expect(fixture.servers[0].acceptedSubmissions.count == 1)
    #expect(
      fixture.servers[0].acceptedSubmissions.first?.envelope.recipients == ["bob@example.test"])
    await until { model.drafts[account]?.isEmpty == true }
    let outbox = try #require(model.outboxes[account])
    await until { outbox.unsentCount == 0 }
  }

  @Test func sendIsRefusedOverTheServersKnownSizeLimitNamingIt() async throws {
    let fixture = try await fixture { server in
      server.setOutgoingInfo(
        OutgoingServerInfo(
          sizeLimit: 2_000, acceptsNonASCIIAddresses: true, accepts8BitContent: true))
    }
    defer { fixture.directory.remove() }
    let model = fixture.model
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    composer.text = "The file."
    await composer.addAttachments([try file("big.bin", size: 10_000, in: fixture.directory)])
    await composer.send()
    #expect(composer.state == .editing)
    let failure = try #require(composer.failure)
    #expect(failure.contains("more than the"))
    #expect(failure.contains("(2000 bytes) the account's outgoing server accepts"))
    #expect(fixture.servers[0].submissions.isEmpty)
    // The draft stays, attachment and all.
    #expect(model.composer(composer.id) === composer)
    await until { model.drafts[fixture.accounts[0].id]?.first?.attachments.count == 1 }

    // Without the attachment it goes.
    let attachment = try #require(composer.attachments.first)
    await composer.removeAttachment(attachment.id)
    #expect(composer.attachments.isEmpty)
    await composer.send()
    #expect(composer.state == .finished)
    #expect(fixture.servers[0].acceptedSubmissions.count == 1)
  }

  @Test func aRefusedMessageReopensAsADraftNamingTheRefusedAddress() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    fixture.servers[0].scriptSubmissionNext(
      .notSent(
        OutgoingFailure(
          .recipientRefused(address: "nobody@example.test", temporary: false),
          serverText: "550 5.1.1 no such user", detail: "the server refused a recipient")))
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test, nobody@example.test"
    composer.subject = "Party"
    composer.text = "Come along."
    await composer.send()

    // The window stays, with the message restored for editing and why it came back.
    #expect(composer.state == .editing)
    #expect(model.composer(composer.id) === composer)
    let notice = try #require(composer.returnedNotice)
    #expect(notice.contains("nobody@example.test"))
    #expect(notice.contains("550 5.1.1 no such user"))
    #expect(composer.to == "bob@example.test, nobody@example.test")
    #expect(composer.subject == "Party")
    #expect(composer.text.hasPrefix("Come along."))
    #expect(!composer.hasUnsavedChanges)
    let outbox = try #require(model.outboxes[account])
    await until { outbox.returnedDrafts.count == 1 && outbox.unsentCount == 0 }

    // Closed and opened again from the drafts, it still says why.
    let draftID = try #require(composer.draftID)
    await composer.close()
    let reopened = try #require(await model.openDraft(draftID))
    #expect(reopened.returnedNotice?.contains("nobody@example.test") == true)

    // Corrected, it goes.
    reopened.to = "bob@example.test"
    await reopened.send()
    #expect(reopened.state == .finished)
    #expect(
      fixture.servers[0].acceptedSubmissions.last?.envelope.recipients == ["bob@example.test"])
    await until { outbox.returnedDrafts.isEmpty }
  }

  @Test func aMessageThatMayHaveBeenSentAsksToSendAgainOrMarkAsSent() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let server = fixture.servers[0]
    server.scriptSubmissionNext(
      .mayHaveBeenAccepted(
        OutgoingFailure(.noAnswer(.connectionLost), detail: "the connection ended")))
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    composer.subject = "Invoice"
    await composer.send()
    // The engine has it: the window closes, and the outbox asks.
    #expect(composer.state == .finished)
    let outbox = try #require(model.outboxes[account])
    await until { outbox.prompt != nil }
    let prompt = try #require(outbox.prompt)
    #expect(prompt.choices == [.sendAgain, .markAsSent, .discard])
    #expect(prompt.choices.map(\.title) == ["Send Again", "Mark as Sent", "Discard"])
    #expect(prompt.title.contains("Invoice"))
    #expect(prompt.message.contains("It may have arrived."))
    let item = try #require(outbox.items.first)
    #expect(item.needsAnswer)
    #expect(item.status == "May have been sent")
    #expect(item.actions == [.sendAgain, .markAsSent, .discard])
    #expect(outbox.unsentCount == 1)

    // Put off, the question goes; the row keeps the choices.
    outbox.postpone(prompt.id)
    #expect(outbox.prompt == nil)
    outbox.ask(about: prompt.id)
    #expect(outbox.prompt?.id == prompt.id)

    await outbox.perform(.markAsSent, on: prompt.id)
    #expect(outbox.failure == nil)
    await until { outbox.unsentCount == 0 }
    #expect(outbox.prompt == nil)
    #expect(server.submissions.count == 1, "marked as sent, not sent again")
  }

  /// Send puts the message in the outbox, then fails before it ends (here, another process held
  /// the data directory's lock, and once it let go the lock file could not be used): the draft
  /// is gone with the queueing, so the window does not go back to editing it, and never says it
  /// was sent or deleted elsewhere or offers to keep a copy (which could send it twice). It says
  /// that the message is in the outbox and why sending stopped, saves nothing, and closes
  /// without asking; quitting is not held up by it.
  @Test func aSendThatFailsOnceTheMessageIsQueuedSaysItIsInTheOutbox() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let engine = try #require(model.engine)
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    await saved(composer)

    // Another process holds the lock: Send queues the message, then waits for the lock.
    let directory = fixture.directory.url
    let lock = try DataDirectoryLock(directory: directory)
    let sending = Task { await composer.send() }
    await servers.clock.waitForSleepers(1)
    #expect(try await engine.outbox(of: account).count == 1)
    lock.release()
    let lockFile = directory.appendingPathComponent(DataDirectoryLock.fileName)
    try FileManager.default.removeItem(at: lockFile)
    try FileManager.default.createDirectory(at: lockFile, withIntermediateDirectories: false)
    servers.clock.advance(by: .seconds(1))
    await sending.value

    #expect(composer.state == .queued)
    let notice = try #require(composer.queuedNotice)
    #expect(notice.hasPrefix("This message was put in the Outbox, then sending it stopped: "))
    #expect(notice.hasSuffix("It is in the Outbox, which sends it or says why it waits."))
    guard case .inOutbox(let entry) = composer.outcome else {
      Issue.record("not in the outbox: \(String(describing: composer.outcome))")
      return
    }
    #expect(entry.state == .queued)
    #expect(!composer.isEditable && !composer.canSend)
    #expect(composer.failure == nil)

    // Nothing more is saved: the draft is not found gone, and no copy is offered.
    composer.text = "Typed after Send"
    #expect(await composer.saveNow())
    await composer.keepAsNewDraft()
    #expect(!composer.draftGone)
    #expect(composer.draftGoneNotice == nil)
    #expect(composer.saveFailure == nil)
    #expect(try await engine.drafts(of: account).isEmpty)
    #expect(try await engine.outbox(of: account).map(\.id) == [entry.id])
    #expect(fixture.servers[0].submissions.isEmpty)
    #expect(await model.saveComposersBeforeQuitting())

    #expect(await composer.close())
    #expect(composer.state == .finished)
    #expect(model.composer(composer.id) == nil)
    #expect(try await engine.drafts(of: account).isEmpty)
  }

  @Test func oneAccountFailingDoesNotHoldTheOthersMessage() async throws {
    let fixture = try await fixture(Self.hosts)
    defer { fixture.directory.remove() }
    let model = fixture.model
    let (first, second) = (fixture.accounts[0].id, fixture.accounts[1].id)
    servers.setAnswering(false, at: Self.hosts[0])

    let failing = try #require(model.composeNewMessage(from: first))
    failing.to = "bob@example.test"
    failing.subject = "From the first"
    await failing.send()
    // The engine has it: it waits in the first account's outbox with its error.
    #expect(failing.state == .finished)
    let firstOutbox = try #require(model.outboxes[first])
    await until { firstOutbox.unsentCount == 1 && firstOutbox.items.first?.lastError != nil }
    let item = try #require(firstOutbox.items.first)
    #expect(item.subject == "From the first")
    #expect(item.lastError?.contains("could not be reached") == true)
    #expect(item.actions.contains(.returnToDrafts))

    let sending = try #require(model.composeNewMessage(from: second))
    sending.to = "carol@example.test"
    sending.subject = "From the second"
    await sending.send()
    #expect(sending.outcome == .sent)
    #expect(fixture.servers[1].acceptedSubmissions.count == 1)
    await until { model.outboxes[second]?.unsentCount == 0 }
    #expect(firstOutbox.unsentCount == 1)

    // Taken back, the first one's message is a draft again, open for editing.
    await firstOutbox.perform(.returnToDrafts, on: item.id)
    #expect(firstOutbox.failure == nil)
    await until { firstOutbox.unsentCount == 0 }
    let reopened = try #require(model.composers.values.first { $0.subject == "From the first" })
    #expect(reopened.accountID == first)
    #expect(reopened.returnedNotice?.contains("taken back") == true)
  }

  @Test func changingTheFromAccountMovesTheDraftWithItsAttachments() async throws {
    let fixture = try await fixture(Self.hosts)
    defer { fixture.directory.remove() }
    let model = fixture.model
    let (first, second) = (fixture.accounts[0].id, fixture.accounts[1].id)
    let composer = try #require(model.composeNewMessage(from: first))
    #expect(composer.accounts.map(\.id) == [first, second])
    composer.to = "bob@example.test"
    composer.subject = "Moving"
    composer.text = "Typed before the move."
    await composer.addAttachments([try file("a.txt", size: 300, in: fixture.directory)])
    await until { model.drafts[first]?.first?.attachments.count == 1 }

    await composer.changeAccount(to: second)
    #expect(composer.failure == nil)
    #expect(composer.accountID == second)
    #expect(composer.account?.emailAddress == "alice1@example.test")
    #expect(composer.attachments.map(\.name) == ["a.txt"])
    await until { model.drafts[first]?.isEmpty == true && model.drafts[second]?.count == 1 }
    let moved = try #require(model.drafts[second]?.first)
    #expect(moved.id == composer.draftID)
    #expect(moved.content.text == "Typed before the move.")

    await composer.send()
    #expect(composer.state == .finished)
    #expect(fixture.servers[0].submissions.isEmpty)
    let sent = try #require(fixture.servers[1].acceptedSubmissions.first)
    #expect(sent.envelope.sender == "alice1@example.test")
  }

  /// A reply or forward stays in the account that holds the original (0026): its window offers
  /// no other account and says why, and asking to move it changes nothing. These drafts are not
  /// linked to an original (as one an earlier build moved to another account, or whose original
  /// was deleted): the window says only that they stay where they are. A new message can change
  /// account.
  @Test func aReplyOrForwardKeepsTheAccountOfTheOriginal() async throws {
    let fixture = try await fixture(Self.hosts)
    defer { fixture.directory.remove() }
    let model = fixture.model
    let engine = try #require(model.engine)
    let (first, second) = (fixture.accounts[0].id, fixture.accounts[1].id)
    for kind in [DraftKind.reply, .replyAll, .forward] {
      let id = try await engine.database.createDraft(
        DraftContent(kind: kind, to: [EmailAddress(address: "bob@example.test")], text: "Hi."),
        for: first, at: servers.clock.now)
      let composer = try #require(await model.openDraft(id))
      #expect(composer.kind == kind)
      #expect(!composer.canChangeAccount)
      let what = kind == .forward ? "A forward" : "A reply"
      #expect(
        composer.fixedAccountReason
          == "\(what) cannot change account: it is sent from the account it is in.")
      // The engine's refusal, which the window never asks for, is said in words too.
      #expect(
        OutgoingText.composeFailure(OutgoingMailError.responseCannotChangeAccount(id, kind: kind))
          == "\(what) cannot change account: it is sent from the account it is in.")

      await composer.changeAccount(to: second)

      #expect(composer.accountID == first)
      #expect(composer.failure == nil)
      #expect(try await engine.draft(id)?.accountID == first)
      #expect(await composer.close())
    }
    let new = try #require(model.composeNewMessage(from: first))
    #expect(new.canChangeAccount)
    #expect(new.fixedAccountReason == nil)
  }

  /// A message that came back keeps its notice when moved to another account only when the
  /// reason is about the message: a refusal by the first account's server is forgotten.
  @Test func aReturnedMessageMovedToAnotherAccountKeepsOnlyAReasonAboutTheMessage() async throws {
    let fixture = try await fixture(Self.hosts)
    defer { fixture.directory.remove() }
    let model = fixture.model
    let (first, second) = (fixture.accounts[0].id, fixture.accounts[1].id)
    let refusals = [
      // The server refused the sender or the message for good: about the account's server.
      (
        OutgoingFailure(
          .refused(temporary: false), serverText: "554 5.7.1 sender not allowed",
          detail: "the server refused the message"), false
      ),
      // A recipient refused for good: about the message, wherever it is sent from.
      (
        OutgoingFailure(
          .recipientRefused(address: "nobody@example.test", temporary: false),
          serverText: "550 5.1.1 no such user", detail: "the server refused a recipient"), true
      ),
    ]
    for (refusal, keepsNotice) in refusals {
      fixture.servers[0].scriptSubmissionNext(.notSent(refusal))
      let composer = try #require(model.composeNewMessage(from: first))
      composer.to = "nobody@example.test"
      composer.subject = "Returned"
      await composer.send()
      #expect(composer.state == .editing)
      let notice = try #require(composer.returnedNotice)
      #expect(notice.contains(try #require(refusal.serverText)))

      await composer.changeAccount(to: second)
      #expect(composer.failure == nil)
      #expect(composer.accountID == second)
      #expect((composer.returnedNotice != nil) == keepsNotice)
      #expect((composer.returned != nil) == keepsNotice)
      await composer.discard()
    }
  }

  // MARK: Replies and forwards

  @Test func replyAndForwardStartFromTheOriginalOrOpenNothing() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let host = Self.hosts[0]
    let fixture = try await fixture(directory: directory) { server in
      for (subject, age) in [("Recent", 1.0), ("Old", 400.0)] {
        let body = Data(
          "From: Carol <carol@example.test>\r\nTo: alice0@example.test\r\nSubject: \(subject)\r\n\r\nText of \(subject).\r\n"
            .utf8)
        server.append(
          MessageHeader(
            uid: 1, subject: subject,
            from: [EmailAddress(name: "Carol", address: "carol@example.test")],
            to: [EmailAddress(address: "alice0@example.test")],
            receivedDate: servers.clock.now.addingTimeInterval(-age * 86_400),
            size: Int64(body.count)),
          body: body, to: "INBOX")
      }
    }
    let model = fixture.model
    let account = fixture.accounts[0].id
    await model.startSync()
    await until { (model.syncStatus.accounts[account]?.bodies.completedRuns ?? 0) >= 1 }
    await until { model.mailboxes[account]?.first?.totalCount == 2 }
    await model.stopSync()
    let inbox = try #require(model.mailboxes[account]?.first)
    model.selectMailbox(inbox.id)
    let list = try #require(model.messageList)
    await until { !list.isLoading && list.messages.count == 2 }
    let recent = try #require(list.messages.first { $0.header.subject == "Recent" }).id
    let old = try #require(list.messages.first { $0.header.subject == "Old" }).id

    let reply = try #require(await model.composeReply(to: recent, all: false))
    #expect(reply.kind == .reply)
    #expect(reply.title == "Re: Recent")
    #expect(reply.to == "Carol <carol@example.test>")
    #expect(reply.text.contains("> Text of Recent."))
    #expect(reply.draftID != nil)
    #expect(model.composeFailure == nil)
    #expect(
      reply.fixedAccountReason
        == "A reply is sent from the account that holds the original message.")

    // The old message's body is on the server only, which cannot be reached: nothing opens.
    servers.setAnswering(false, at: host)
    let before = model.composers.count
    #expect(await model.composeForward(of: old) == nil)
    #expect(model.composers.count == before)
    let failure = try #require(model.composeFailure)
    #expect(failure.contains("could not be opened"))
    await until { model.drafts[account]?.count == 1 }
  }

  // MARK: The outgoing server and accounts

  @Test func theAddAccountFormChecksTheOutgoingServerAndShowsARejectedPassword() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let host = Self.hosts[0]
    servers.add(host, password: "secret")
    servers.setOutgoingPassword("smtp-secret", at: host)
    let model = AppModel(environment: servers.environment(.directory(directory.url)))
    await model.open()

    let form = model.makeAddAccountForm()
    form.emailAddress = "alice@example.test"
    form.host = host
    form.password = "secret"
    #expect(form.asksForOutgoingServer)
    #expect(!form.checksOutgoingServer, "without a preset it may be left for later")
    form.outgoing.host = host
    form.outgoing.security = .startTLS
    #expect(form.outgoing.port == 587)
    form.outgoing.usesSeparatePassword = true
    #expect(form.problems == [.outgoing(.passwordMissing)])
    form.outgoing.password = "wrong"
    await form.submit()

    // The account is added; its outgoing server is not, and the form says why as it says it
    // for the incoming one.
    guard case .outgoingFailed(let account, let failure) = form.state else {
      Issue.record("not refused: \(form.state)")
      return
    }
    #expect(failure == .passwordRejected(server: "\(host):587", hint: nil))
    #expect(failure.message.contains("\(host):587"))
    #expect(model.accounts.map(\.id) == [account.id])
    #expect(model.accounts.first?.outgoing.host == "")
    #expect(servers.credentials.outgoingSecrets[account.id] == nil)
    #expect(form.addedWithoutOutgoingServer == account)

    // An emptied server name is a problem to fix ("Set Up Later" leaves it for later), not a
    // server to check.
    form.outgoing.host = ""
    await form.submit()
    #expect(form.visibleProblems.contains(.outgoing(.hostMissing)))
    #expect(!form.canSubmit)
    #expect(form.addedWithoutOutgoingServer == account)
    form.outgoing.host = host

    // Submitting again checks the outgoing server only.
    form.outgoing.password = "smtp-secret"
    await form.submit()
    guard case .added(let added) = form.state else {
      Issue.record("not added: \(form.state)")
      return
    }
    #expect(added.id == account.id)
    #expect(model.accounts.count == 1)
    #expect(model.accounts.first?.outgoing.host == host)
    #expect(model.accounts.first?.outgoing.port == 587)
    #expect(servers.credentials.outgoingSecrets[account.id] == .password("smtp-secret"))
    #expect(form.outgoing.password.isEmpty)

    // The account's settings change it later the same way.
    let settings = model.makeOutgoingServerForm(for: try #require(model.accounts.first))
    #expect(settings.fields.host == host)
    #expect(settings.fields.port == 587)
    settings.passwordChoice = .sameAsIncoming
    await settings.submit()
    #expect(settings.state == .failed(.passwordRejected(server: "\(host):587", hint: nil)))
    #expect(servers.credentials.outgoingSecrets[account.id] == .password("smtp-secret"))
    servers.setOutgoingPassword("secret", at: host)
    await settings.submit()
    #expect(settings.state == .saved)
    #expect(servers.credentials.outgoingSecrets[account.id] == nil)

    // A preset's outgoing server is used as it is, unless set by hand.
    let preset = model.makeAddAccountForm()
    preset.emailAddress = "someone@gmail.com"
    #expect(!preset.asksForOutgoingServer)
    preset.setsOutgoingServer = true
    #expect(preset.asksForOutgoingServer)
    #expect(preset.checksOutgoingServer)
  }

  @Test func theSentSettingsAreChosenPerAccount() async throws {
    let fixture = try await fixture(Self.hosts)
    defer { fixture.directory.remove() }
    let model = fixture.model
    let outbox = try #require(model.outboxes[fixture.accounts[0].id])
    let other = try #require(model.outboxes[fixture.accounts[1].id])
    await until { outbox.settings != nil && outbox.effectiveCopyMode == .append }
    #expect(outbox.settings?.copyMode == nil)
    #expect(!outbox.serverMarksSentMailbox)

    await outbox.setCopyMode(SentCopyMode.none)
    #expect(outbox.failure == nil)
    await until { outbox.effectiveCopyMode == SentCopyMode.none }
    #expect(outbox.settings?.copyMode == SentCopyMode.none)
    #expect(OutboxModel.title(of: outbox.settings?.copyMode) == "Don’t keep a copy")
    await until { other.settings != nil }
    #expect(other.settings?.copyMode == nil, "the other account keeps its own")

    await outbox.setCopyMode(nil)
    await until { outbox.settings?.copyMode == nil && outbox.effectiveCopyMode == .append }
    #expect(OutboxModel.title(of: nil) == "Provider’s default")
  }

  @Test func removingAnAccountWithUnsentMailAsksFirstNamingTheCount() async throws {
    let fixture = try await fixture(Self.hosts)
    defer { fixture.directory.remove() }
    let model = fixture.model
    let (first, second) = (fixture.accounts[0].id, fixture.accounts[1].id)
    servers.setAnswering(false, at: Self.hosts[0])
    let composer = try #require(model.composeNewMessage(from: first))
    composer.to = "bob@example.test"
    await composer.send()
    let outbox = try #require(model.outboxes[first])
    await until { outbox.unsentCount == 1 }

    await model.requestRemoval(of: first)
    let prompt = try #require(model.accountPrompt)
    #expect(prompt.unsentCount == 1)
    #expect(prompt.message.contains("1 unsent message"))
    #expect(prompt.confirmTitle == "Discard Unsent Mail and Remove")
    // Nothing is removed before the answer; dismissed, nothing is.
    #expect(model.accounts.map(\.id) == [first, second])
    model.cancelAccountPrompt()
    #expect(model.accounts.map(\.id) == [first, second])
    #expect(model.outboxes[first]?.unsentCount == 1)

    await model.requestRemoval(of: first)
    await model.confirmAccountRemoval()
    #expect(model.accountFailure == nil)
    #expect(model.accountPrompt == nil)
    #expect(model.accounts.map(\.id) == [second])
    #expect(model.outboxes[first] == nil)
    #expect(model.drafts[first] == nil)

    // Without unsent mail, the question says nothing of it.
    await model.requestRemoval(of: second)
    let plain = try #require(model.accountPrompt)
    #expect(plain.unsentCount == 0)
    #expect(!plain.message.contains("unsent"))
    #expect(plain.confirmTitle == "Remove Account")
    await model.confirmAccountRemoval()
    #expect(model.accounts.isEmpty)
  }

  @Test func confirmingTheRemovalCountsTheOutboxAgainAndAsksAgainWhenItChanged() async throws {
    let fixture = try await fixture(Self.hosts)
    defer { fixture.directory.remove() }
    let model = fixture.model
    let (first, second) = (fixture.accounts[0].id, fixture.accounts[1].id)
    servers.setAnswering(false, at: Self.hosts[0])
    let outbox = try #require(model.outboxes[first])
    let composer = try #require(model.composeNewMessage(from: first))
    composer.to = "bob@example.test"
    await composer.send()
    await until { outbox.unsentCount == 1 }
    await model.requestRemoval(of: first)
    let prompt = try #require(model.accountPrompt)
    #expect(prompt.unsentCount == 1)

    // While the question is up, another message is sent from a compose window.
    let another = try #require(model.composeNewMessage(from: first))
    another.to = "carol@example.test"
    await another.send()
    await until { outbox.unsentCount == 2 }

    // The answer to the old question removes nothing: the question is asked again.
    await model.confirmAccountRemoval(prompt)
    #expect(model.accounts.map(\.id) == [first, second])
    #expect(model.accountPrompt?.unsentCount == 2)
    #expect(model.accountPrompt?.message.contains("2 unsent messages") == true)
    #expect(model.outboxes[first]?.unsentCount == 2)

    await model.confirmAccountRemoval()
    #expect(model.accounts.map(\.id) == [second])
  }

  // MARK: Closing, quitting and the From account

  @Test func aWindowWhoseDraftCannotBeSavedStaysOpenWhenClosed() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    await saved(composer)
    // The store refuses the window's next save.
    try await refuseChanges(of: try #require(composer.draftID), fixture)
    composer.text = "Important words"

    let closed = await composer.close()
    #expect(!closed)
    #expect(composer.state == .editing)
    #expect(model.composer(composer.id) === composer, "still reachable, to open again")
    #expect(composer.failure?.contains("could not be saved") == true)
    #expect(composer.text == "Important words")
    #expect(!composer.draftGone)
  }

  /// The draft is sent elsewhere (the command-line client's `drafts send`) while its window is
  /// open, and the user types on: the autosave finds it gone. The window says so, takes no more
  /// changes and does not close; the user keeps what it holds as a new draft, which then saves
  /// and closes as any.
  @Test func aWindowWhoseDraftWasSentElsewhereKeepsItsTextAsANewDraft() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let engine = try #require(model.engine)
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    composer.subject = "Plans"
    await saved(composer)
    let sent = try #require(composer.draftID)
    _ = try await engine.sendDraft(sent)
    #expect(fixture.servers[0].acceptedSubmissions.count == 1)

    composer.text = "Typed after it was sent"
    await servers.clock.waitForSleepers(1)
    servers.clock.advance(by: .seconds(ComposeModel.autosaveDelay))
    await until { composer.draftGone }
    #expect(composer.saveFailure == nil)
    #expect(!composer.isEditable && !composer.canSend)
    let notice = try #require(composer.draftGoneNotice)
    #expect(notice.contains("sent or deleted elsewhere"))
    #expect(notice.contains("Keep it as a new draft, or close it without saving."))
    #expect(!notice.contains("attachments"))
    #expect(await composer.close() == false)
    #expect(model.composer(composer.id) === composer)
    // Nothing more is saved, nor sent.
    await composer.send()
    #expect(composer.state == .editing)
    #expect(fixture.servers[0].acceptedSubmissions.count == 1)

    await composer.keepAsNewDraft()
    #expect(!composer.draftGone)
    #expect(composer.draftGoneNotice == nil)
    let kept = try #require(composer.draftID)
    #expect(kept != sent)
    #expect(composer.kind == .new)
    #expect(composer.isEditable)
    await saved(composer)
    let draft = try #require(try await engine.draft(kept))
    #expect(draft.accountID == account)
    #expect(draft.content.text == "Typed after it was sent")
    #expect(draft.content.subject == "Plans")
    #expect(draft.content.to.map(\.address) == ["bob@example.test"])
    #expect(await composer.close())
    #expect(model.composer(composer.id) == nil)
  }

  /// A reply whose draft was discarded elsewhere is found gone when it is closed; the user
  /// closes it without saving, and nothing is kept.
  @Test func aWindowWhoseDraftWasDiscardedElsewhereClosesWithoutSaving() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let engine = try #require(model.engine)
    let id = try await engine.database.createDraft(
      DraftContent(kind: .reply, to: [EmailAddress(address: "bob@example.test")], text: "Hi."),
      for: account, at: servers.clock.now)
    let composer = try #require(await model.openDraft(id))
    try await engine.discardDraft(id)
    composer.text = "Never saved"

    #expect(await composer.close() == false)
    #expect(composer.draftGone)
    #expect(composer.state == .editing)

    composer.closeWithoutSaving()
    #expect(composer.state == .finished)
    #expect(model.composer(composer.id) == nil)
    #expect(try await engine.drafts(of: account).isEmpty)
  }

  /// A window with an attachment whose draft is discarded elsewhere says that its attachments
  /// were not kept (their files went with the draft); kept as a new draft, it has none.
  @Test func aWindowWhoseDraftWentElsewhereSaysItsAttachmentsWereNotKept() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let engine = try #require(model.engine)
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    await composer.addAttachments([try file("notes.txt", size: 300, in: fixture.directory)])
    #expect(composer.attachments.map(\.name) == ["notes.txt"])
    await saved(composer)
    try await engine.discardDraft(try #require(composer.draftID))
    composer.text = "Typed after it was discarded"

    #expect(await composer.close() == false)
    #expect(composer.draftGone)
    let notice = try #require(composer.draftGoneNotice)
    #expect(
      notice.contains(
        "so what is written here is no longer saved. Its attachments were not kept. Keep it as "
          + "a new draft, or close it without saving."), "\(notice)")

    await composer.keepAsNewDraft()
    #expect(composer.attachments.isEmpty)
    #expect(composer.draftGoneNotice == nil)
    await saved(composer)
    let keptID = try #require(composer.draftID)
    let kept = try #require(try await engine.draft(keptID))
    #expect(kept.content.text == "Typed after it was discarded")
    #expect(kept.attachments.isEmpty)
  }

  /// Quitting with a window whose draft is gone elsewhere is refused until the user chooses:
  /// the window says so; once it is kept as a new draft (or closed), the app quits.
  @Test func quittingWaitsForAChoiceAboutADraftGoneElsewhere() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let engine = try #require(model.engine)
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    await saved(composer)
    try await engine.discardDraft(try #require(composer.draftID))
    composer.text = "Typed just before quitting"

    #expect(await model.saveComposersBeforeQuitting() == false)
    #expect(composer.draftGone)
    #expect(composer.failure?.contains("did not quit") == true)
    #expect(composer.failure?.contains("keep this message as a new draft") == true)
    #expect(await model.saveComposersBeforeQuitting() == false)

    await composer.keepAsNewDraft()
    #expect(composer.failure == nil)
    #expect(await model.saveComposersBeforeQuitting())
    let drafts = try await engine.drafts(of: account)
    #expect(drafts.map(\.content.text) == ["Typed just before quitting"])
  }

  @Test func quittingSavesEveryOpenWindowWithoutWaitingForTheDelay() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let first = try #require(model.composeNewMessage())
    first.to = "bob@example.test"
    await saved(first)
    let second = try #require(model.composeNewMessage())
    second.to = "carol@example.test"
    await saved(second)
    first.text = "Typed just before quitting"
    second.subject = "Also just before"
    #expect(first.hasUnsavedChanges && second.hasUnsavedChanges)
    #expect(model.hasOpenComposers)

    // The clock is not moved: only the quit saves them.
    #expect(await model.saveComposersBeforeQuitting())
    #expect(!first.hasUnsavedChanges && !second.hasUnsavedChanges)
    #expect(first.failure == nil && second.failure == nil)
    await until {
      let drafts = model.drafts[account] ?? []
      return drafts.contains { $0.content.text == "Typed just before quitting" }
        && drafts.contains { $0.content.subject == "Also just before" }
    }
    // The windows stay as they are.
    #expect(first.state == .editing && second.state == .editing)
  }

  @Test func aSaveThatFailsWhenQuittingKeepsTheAppOpenAndSaysWhyInItsWindow() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let failing = try #require(model.composeNewMessage())
    failing.to = "bob@example.test"
    await saved(failing)
    let other = try #require(model.composeNewMessage())
    other.to = "carol@example.test"
    await saved(other)
    // The store refuses the first window's next save.
    try await refuseChanges(of: try #require(failing.draftID), fixture)
    failing.text = "Typed just before quitting"
    other.text = "Saved all the same"

    #expect(await model.saveComposersBeforeQuitting() == false)
    let failure = try #require(failing.failure)
    #expect(failure.contains("could not be saved"))
    #expect(failure.contains("did not quit"))
    #expect(failing.state == .editing)
    #expect(failing.text == "Typed just before quitting")
    #expect(model.composer(failing.id) === failing)
    // The other window was saved, and says nothing.
    #expect(other.failure == nil)
    #expect(!other.hasUnsavedChanges)
    await until {
      model.drafts[account]?.contains { $0.content.text == "Saved all the same" } == true
    }
  }

  /// The save is held by another connection's write transaction: it does not return until the
  /// test ends that transaction. The time limit runs on the manual clock.
  @Test func aSaveThatDoesNotEndWhenQuittingKeepsTheAppOpenAfterTheLimit() async throws {
    let fixture = try await fixture(configure: { $0.busyTimeout = 600 })
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    await saved(composer)
    composer.text = "Typed just before quitting"
    let file = fixture.directory.url.appendingPathComponent(MailAppEnvironment.databaseFileName)
    let holder = try await WriteHolder(file)

    let clock = servers.clock
    let limit = clock.now.addingTimeInterval(AppModel.quitSaveLimit)
    let quitting = Task { await model.saveComposersBeforeQuitting() }
    // The quit's time limit is asleep on the clock (the autosave was cancelled by the quit).
    while !clock.sleeperDeadlines.contains(limit) { await Task.yield() }
    #expect(composer.failure == nil)
    clock.advance(to: limit)
    #expect(await quitting.value == false)
    let failure = try #require(composer.failure)
    #expect(failure.contains("still being saved after \(Int(AppModel.quitSaveLimit)) seconds"))
    #expect(failure.contains("did not quit"))
    #expect(composer.state == .editing)
    #expect(model.composer(composer.id) === composer)

    // The save goes on, and ends once the other connection lets go; the notice goes with it.
    await holder.release()
    await saved(composer)
    await until { composer.failure == nil }
    await until {
      model.drafts[account]?.first?.content.text == "Typed just before quitting"
    }
    #expect(await model.saveComposersBeforeQuitting())
  }

  /// Two quits each find the window's save still running. The save of the first ends while
  /// the second's still runs: the window keeps saying the draft is still being saved, until
  /// the second's ends too.
  @Test func anEarlierQuitsSaveDoesNotClearALaterQuitsNotice() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    await saved(composer)
    let gate = SaveGate()
    composer.beforeEachSave = { await gate.enter() }
    let clock = servers.clock

    // The first quit: its save waits at the gate past the limit.
    composer.text = "Typed before the first quit"
    let firstLimit = clock.now.addingTimeInterval(AppModel.quitSaveLimit)
    let first = Task { await model.saveComposersBeforeQuitting() }
    while !clock.sleeperDeadlines.contains(firstLimit) { await Task.yield() }
    await until { gate.entered == 1 }
    clock.advance(to: firstLimit)
    #expect(await first.value == false)
    #expect(composer.failure?.contains("still being saved") == true)

    // The second quit: its save waits behind the first's, past its own limit.
    composer.text = "Typed before the second quit"
    let secondLimit = clock.now.addingTimeInterval(AppModel.quitSaveLimit)
    let second = Task { await model.saveComposersBeforeQuitting() }
    while !clock.sleeperDeadlines.contains(secondLimit) { await Task.yield() }
    clock.advance(to: secondLimit)
    #expect(await second.value == false)
    let notice = try #require(composer.failure)
    #expect(notice.contains("still being saved"))

    // The first quit's save ends; the second's starts and waits at the gate.
    gate.openNext()
    await until { gate.entered == 2 }
    for _ in 0..<1_000 { await Task.yield() }
    #expect(composer.failure == notice)

    // The second quit's save ends: the notice goes.
    gate.openNext()
    await until { composer.failure == nil }
    await saved(composer)
    await until {
      model.drafts[account]?.first?.content.text == "Typed before the second quit"
    }
    #expect(await model.saveComposersBeforeQuitting())
  }

  /// A file attached to an empty new message makes its draft at once, with nothing typed (no
  /// unsaved change): when another connection holds that save past the limit, the window still
  /// says why the app did not quit.
  @Test func aDraftBeingMadeForAFileWhenQuittingSaysWhyTheAppStaysOpen() async throws {
    let fixture = try await fixture(configure: { $0.busyTimeout = 600 })
    defer { fixture.directory.remove() }
    let model = fixture.model
    let account = fixture.accounts[0].id
    let attachment = try file("a.txt", size: 300, in: fixture.directory)
    let composer = try #require(model.composeNewMessage())
    let file = fixture.directory.url.appendingPathComponent(MailAppEnvironment.databaseFileName)
    let holder = try await WriteHolder(file)
    let attaching = Task { await composer.addAttachments([attachment]) }
    await until { composer.attachmentsBeingAdded == 1 }
    #expect(!composer.hasUnsavedChanges)

    let clock = servers.clock
    let limit = clock.now.addingTimeInterval(AppModel.quitSaveLimit)
    let quitting = Task { await model.saveComposersBeforeQuitting() }
    while !clock.sleeperDeadlines.contains(limit) { await Task.yield() }
    clock.advance(to: limit)
    #expect(await quitting.value == false)
    let failure = try #require(composer.failure)
    #expect(failure.contains("still being saved after \(Int(AppModel.quitSaveLimit)) seconds"))
    #expect(composer.draftID == nil)
    #expect(model.composer(composer.id) === composer)

    // The draft is made, and the file attached, once the other connection lets go.
    await holder.release()
    await attaching.value
    #expect(composer.attachments.map(\.name) == ["a.txt"])
    await until { composer.failure == nil }
    await until { model.drafts[account]?.first?.attachments.count == 1 }
    #expect(await model.saveComposersBeforeQuitting())
  }

  /// The save the quit waited for fails after the limit: the window then says why it failed,
  /// not that it is still being saved.
  @Test func aSaveThatFailsAfterTheQuitLimitShowsItsFailureInPlaceOfTheNotice() async throws {
    let fixture = try await fixture(configure: { $0.busyTimeout = 600 })
    defer { fixture.directory.remove() }
    let model = fixture.model
    let composer = try #require(model.composeNewMessage())
    composer.to = "bob@example.test"
    await saved(composer)
    let draft = try #require(composer.draftID)
    composer.text = "Typed just before quitting"
    let file = fixture.directory.url.appendingPathComponent(MailAppEnvironment.databaseFileName)
    let holder = try await WriteHolder(file)

    let clock = servers.clock
    let limit = clock.now.addingTimeInterval(AppModel.quitSaveLimit)
    let quitting = Task { await model.saveComposersBeforeQuitting() }
    while !clock.sleeperDeadlines.contains(limit) { await Task.yield() }
    clock.advance(to: limit)
    #expect(await quitting.value == false)
    #expect(composer.failure?.contains("still being saved") == true)
    #expect(composer.saveFailure == nil)

    // The other connection makes the store refuse the draft's changes, so the save fails.
    await holder.release(committing: Self.refusingChanges(of: draft))
    await until { composer.saveFailure != nil && composer.failure == nil }
    #expect(composer.saveFailure?.contains("could not be saved") == true)
    #expect(composer.state == .editing)
    #expect(composer.text == "Typed just before quitting")
    #expect(model.composer(composer.id) === composer)
  }

  @Test func theFromAccountCannotChangeWhileFilesAreBeingAttached() async throws {
    let fixture = try await fixture(Self.hosts)
    defer { fixture.directory.remove() }
    let model = fixture.model
    let (first, second) = (fixture.accounts[0].id, fixture.accounts[1].id)
    let composer = try #require(model.composeNewMessage(from: first))
    composer.to = "bob@example.test"
    await saved(composer)
    #expect(composer.canChangeAccount)

    composer.attachmentsBeingAdded = 1
    #expect(!composer.canChangeAccount)
    await composer.changeAccount(to: second)
    #expect(composer.accountID == first)
    // Read from the store: the app model's list of drafts follows it some turns later.
    let id = try #require(composer.draftID)
    #expect(try await model.engine?.draft(id)?.accountID == first)

    composer.attachmentsBeingAdded = 0
    await composer.changeAccount(to: second)
    #expect(composer.accountID == second)
    #expect(try await model.engine?.draft(id)?.accountID == second)

    // The store's refusal of a file of another account is said in words.
    let text = OutgoingText.composeFailure(
      OutgoingMailError.outgoingFileOfAnotherAccount(name: "a.txt"))
    #expect(text.contains("“a.txt”"))
    #expect(!text.contains("outgoingFileOfAnotherAccount"))
  }

  @Test func newMessageBeforeTheStoreIsOpenSaysSo() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let model = AppModel(environment: servers.environment(.directory(directory.url)))
    #expect(model.composeNewMessage() == nil)
    let failure = try #require(model.composeFailure)
    #expect(!failure.contains("Add an account"))
    #expect(failure.contains("not open"))
    #expect(model.newMessageUnavailableReason == failure)
  }

  /// The New Message command is disabled with this reason, which the window shows with the
  /// store's failure.
  @Test func newMessageWhenTheStoreFailedToOpenSaysSo() async throws {
    let model = AppModel(
      environment: servers.environment(.unavailable(reason: "the app is not running sandboxed")))
    await model.open()
    guard case .failed = model.storeState else {
      Issue.record("unexpected state \(model.storeState)")
      return
    }
    let reason = try #require(model.newMessageUnavailableReason)
    #expect(reason.contains("could not be opened"))
    #expect(model.composeNewMessage() == nil)
    #expect(model.composeFailure == reason)
  }

  @Test func newMessageIsAvailableOnceTheStoreIsOpenWithAnAccount() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let model = AppModel(environment: servers.environment(.directory(directory.url)))
    await model.open()
    #expect(model.newMessageUnavailableReason?.contains("Add an account") == true)
    let fixture = try await fixture(directory: directory)
    #expect(fixture.model.newMessageUnavailableReason == nil)
  }

  // MARK: Rules

  @Test func theMessageMenuActsForTheMainWindowOnlyAndSendForAComposeWindow() {
    #expect(AppCommand.live(in: .compose) == [.newMessage, .send])
    #expect(AppCommand.live(in: .main) == Set(AppCommand.allCases).subtracting([.send]))
    #expect(AppCommand.live(in: .none) == [.newMessage])
    #expect(!AppCommand.delete.isLive(in: .compose), "⌘⌫ in a compose window deletes text")
  }

  /// A sheet over the main window (adding an account, its settings, a question) takes the
  /// keys: ⌘⌫ in its text field deletes text, not the selected message.
  @Test func theMessageMenuDoesNotActForTheMainWindowWhileASheetIsUp() {
    #expect(AppCommand.live(in: .mainWithSheet) == [.newMessage])
    #expect(!AppCommand.delete.isLive(in: .mainWithSheet))
    typealias Window = AppCommand.Window
    #expect(Window.focused(composing: false, mainWindow: true, sheetOverMain: false) == .main)
    #expect(
      Window.focused(composing: false, mainWindow: true, sheetOverMain: true) == .mainWithSheet)
    #expect(Window.focused(composing: true, mainWindow: true, sheetOverMain: true) == .compose)
    #expect(Window.focused(composing: false, mainWindow: false, sheetOverMain: true) == .none)
  }

  @Test func theModelsQuestionsAndFailuresCoverTheMainWindow() async throws {
    let fixture = try await fixture()
    defer { fixture.directory.remove() }
    let model = fixture.model
    #expect(!model.presentsOverMainWindow)
    // The removal of an account asks first.
    await model.requestRemoval(of: fixture.accounts[0].id)
    #expect(model.accountPrompt != nil)
    #expect(model.presentsOverMainWindow)
    model.cancelAccountPrompt()
    #expect(!model.presentsOverMainWindow)
    model.composeFailure = "The message could not be opened."
    #expect(model.presentsOverMainWindow)
    model.dismissComposeFailure()
    model.actionFailure = "The action was not done."
    #expect(model.presentsOverMainWindow)
    model.dismissActionFailure()
    model.accountFailure = "The account could not be removed."
    #expect(model.presentsOverMainWindow)
    model.dismissAccountFailure()
    #expect(!model.presentsOverMainWindow)
    // Why an attachment could not be opened or saved, over the reading view.
    model.reader.attachmentFailed(AttachmentFailure("a.txt could not be saved."))
    #expect(model.presentsOverMainWindow)
    model.reader.dismissAttachmentFailure()
    #expect(!model.presentsOverMainWindow)
  }

  @Test func aKnownHoldIsTheSentSettingsOne() {
    let hold = SendingHold(
      failure: SendFailure(reason: .authenticationRejected, message: "535 rejected"),
      since: Date(timeIntervalSince1970: 0))
    // Released in the settings: an entry's older copy of it does not bring the notice back.
    #expect(OutboxModel.hold(settings: SentSettings(), entryHolds: [hold]) == nil)
    #expect(OutboxModel.hold(settings: SentSettings(hold: hold), entryHolds: [nil]) == hold)
    // Before the settings are read, the entries tell.
    #expect(OutboxModel.hold(settings: nil, entryHolds: [nil, hold]) == hold)
  }
}

/// Holds each save of a compose window at its start (``ComposeModel/beforeEachSave``) until the
/// test lets it go, one at a time, in order.
@MainActor
@Observable
private final class SaveGate {
  /// How many saves reached the gate.
  private(set) var entered = 0
  @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

  func enter() async {
    entered += 1
    await withCheckedContinuation { waiting.append($0) }
  }

  /// Lets the save that reached the gate first, of those waiting, go on.
  func openNext() {
    waiting.removeFirst().resume()
  }
}
