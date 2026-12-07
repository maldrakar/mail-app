import Foundation
import MailContent
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import MailSync
import Synchronization
import Testing

@testable import MailEngine
@testable import MailStore

/// Composing and sending through the engine (0026, 0027): drafts (new, reply, reply to all,
/// forward, attachments), sending a draft or a message composed in one call, the outbox and
/// what the user does with it, the Sent settings and copies kept on this device, the hold on
/// an account's sending, and removing an account with unsent mail. Two accounts throughout
/// (0011); everything on fake servers, on a data directory of its own, with a manual clock.
@Suite(.timeLimit(.minutes(1)))
struct MailEngineComposeTests {
  // MARK: Fixtures

  /// A message to reply to: from Bob, to the account and Carol, in a thread.
  static let original = MailEngineReadingTests.wire(
    """
    From: Bob <bob@example.test>
    To: alice@example.test
    Cc: Carol <carol@example.test>
    Subject: Plans
    Date: Thu, 28 May 2026 12:00:00 +0000
    Message-ID: <plans@example.test>
    References: <earlier@example.test>
    Content-Type: text/plain; charset=utf-8

    Shall we meet?
    """)

  /// A message whose sender cannot be written: a reply has no one to go to.
  static let junk = MailEngineReadingTests.wire(
    """
    From: undisclosed
    Subject: Junk
    Content-Type: text/plain; charset=utf-8

    Buy now.
    """)

  /// The fixtures as each account's INBOX holds them: UIDs 1, 2, 3.
  static let fixtures = [original, MailEngineReadingTests.withAttachments, junk]

  /// One data directory with two accounts on fake servers.
  final class Rig: Sendable {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MailEngineCompose-\(UUID().uuidString)", isDirectory: true)
    let credentials = InMemoryCredentialStore()
    let clock = ManualSyncClock()
    let accounts = FakeAccounts()
    let alice: Account
    let bob: Account
    let aliceServer: FakeMailServer
    let bobServer: FakeMailServer

    init(mailboxes: [ProviderMailbox] = FakeMailServer.standardMailboxes) {
      alice = Self.account("alice", address: "alice@example.test")
      // White space around the address: the sender is the address without it.
      bob = Self.account("Bob Builder", address: " bob@example.test ")
      aliceServer = FakeMailServer(mailboxes: mailboxes)
      bobServer = FakeMailServer(mailboxes: mailboxes)
    }

    static func account(_ name: String, address: String) -> Account {
      Account(
        displayName: name, emailAddress: address, providerKind: .genericIMAP,
        incoming: ServerSettings(
          host: "imap.example.test", port: 993, security: .tls, username: name),
        outgoing: ServerSettings(
          host: "smtp.example.test", port: 465, security: .tls, username: name))
    }

    var database: URL { url.appendingPathComponent("mail.sqlite") }

    /// A new engine on the directory, with a database connection of its own.
    func engine() throws -> MailEngine {
      // No wait for another holder of the directory's lock: it would wait on the manual clock.
      var policy = SyncPolicy(batchSize: 10)
      policy.sendLockWait = .zero
      return MailEngine(
        database: try MailDatabase.open(at: database), credentialStore: credentials,
        providerFactory: accounts.factory(credentials), clock: clock, random: { 0 },
        policy: policy, reportBug: { Issue.record("bug: \($0)") }, bodiesDirectory: url)
    }

    /// Puts the fixtures in both INBOXes, received `age` days ago, and syncs both accounts
    /// once with an engine that then stops. Bodies older than the retention period stay on the
    /// server.
    func setUp(age: Double = 1) async throws {
      for server in [aliceServer, bobServer] {
        for fixture in MailEngineComposeTests.fixtures {
          server.append(
            MessageHeader(
              uid: 1, receivedDate: clock.now - age * 86_400, size: Int64(fixture.count)),
            body: fixture, to: "INBOX")
        }
      }
      accounts.add(alice.id, server: aliceServer, password: "pw-a")
      accounts.add(bob.id, server: bobServer, password: "pw-b")
      let syncing = try engine()
      try await syncing.addAccount(alice, secret: .password("pw-a"))
      try await syncing.addAccount(bob, secret: .password("pw-b"))
      try await syncing.start()
      for id in [alice.id, bob.id] {
        for await status in syncing.statusUpdates()
        where (status.accounts[id]?.finishedPasses ?? 0) >= 1
          && (status.accounts[id]?.bodies.completedRuns ?? 0) >= 1
        { break }
      }
      await syncing.stop()
    }

    func server(_ account: Account) -> FakeMailServer {
      account.id == alice.id ? aliceServer : bobServer
    }

    /// The stored message with `uid` in the account's INBOX.
    func message(_ uid: UInt32, of account: Account, in engine: MailEngine) async throws
      -> MessageID
    {
      let inbox = try #require(
        try await engine.database.mailboxes(of: account.id).first { $0.mailbox.path == "INBOX" })
      let page = try await engine.database.messages(in: inbox.id, limit: 100)
      return try #require(page.messages.first { $0.header.uid == uid }).id
    }

    /// The names of the account's outgoing files on disk.
    func outgoingFiles(of account: Account) -> Set<String> {
      let folder = BodyStore(directory: url, database: try! MailDatabase.inMemory())
        .accountDirectory(account.id)
      let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      return Set(names.filter { $0.hasSuffix(".outgoing") })
    }

    func accountDirectoryExists(_ account: Account) -> Bool {
      let folder = BodyStore(directory: url, database: try! MailDatabase.inMemory())
        .accountDirectory(account.id)
      return FileManager.default.fileExists(atPath: folder.path)
    }

    /// Writes a file to attach, outside the data directory.
    func file(_ name: String, _ bytes: Data) throws -> URL {
      let folder = url.appendingPathComponent("user-files", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let file = folder.appendingPathComponent(name)
      try bytes.write(to: file)
      return file
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
  }

  static let attachment = Data((0..<3_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })

  static func text(_ submission: FakeMailServer.Submission) -> String {
    String(decoding: submission.content ?? Data(), as: UTF8.self)
  }

  /// The Message-IDs of the messages in a mailbox on the server.
  static func messageIDs(in path: String, on server: FakeMailServer) -> [String] {
    server.uids(in: path).ascending.compactMap { server.header(uid: $0, in: path)?.messageIDHeader }
  }

  static func messageID(of submission: FakeMailServer.Submission) -> String? {
    text(submission).split(separator: "\r\n").first { $0.hasPrefix("Message-ID: ") }
      .map { String($0.dropFirst("Message-ID: ".count)) }
  }

  static func waits() -> SubmissionOutcome {
    .notSent(OutgoingFailure(.noAnswer(.connectionLost), detail: "the connection was lost"))
  }

  static let lostAnswer = SubmissionOutcome.mayHaveBeenAccepted(
    OutgoingFailure(.noAnswer(.connectionLost), detail: "the connection was lost after the end"))

  static func entry(_ outcome: SendOutcome) -> OutboxEntry? {
    switch outcome {
    case .inOutbox(let entry), .leftForSyncingProcess(let entry): entry
    case .sent, .returned, .noLongerInOutbox: nil
    }
  }

  // MARK: 1. Drafts

  @Test func draftsAreMadeChangedListedAndObservedPerAccount() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    var updates = engine.draftUpdates(of: rig.alice.id).makeAsyncIterator()
    #expect(try await updates.next() == [])

    let draft = try await engine.createDraft(
      for: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Hi",
      text: "Hello")
    let other = try await engine.createDraft(for: rig.bob.id, subject: "Bob's")
    #expect(draft.content.kind == .new)
    #expect(draft.accountID == rig.alice.id)
    #expect(try await engine.drafts(of: rig.alice.id).map(\.id) == [draft.id])
    #expect(try await engine.drafts(of: rig.bob.id).map(\.id) == [other.id])

    let changed = try await engine.updateDraft(
      draft.id, to: [EmailAddress(name: "Y", address: "y@example.org")], cc: [],
      bcc: [EmailAddress(address: "z@example.org")], subject: "Hey", text: "Hello again")
    #expect(changed.content.to == [EmailAddress(name: "Y", address: "y@example.org")])
    #expect(changed.content.bcc == [EmailAddress(address: "z@example.org")])
    #expect(changed.content.subject == "Hey")
    #expect(changed.content.text == "Hello again")
    #expect(try await engine.draft(draft.id) == changed)

    // The attachment is a copy: the user's file can go.
    let file = try rig.file("notes.txt", Self.attachment)
    let attached = try await engine.addAttachment(file, to: draft.id)
    try FileManager.default.removeItem(at: file)
    #expect(attached.name == "notes.txt")
    #expect(attached.mediaType == "text/plain")
    let copy = try engine.outgoingStorage().outgoingFileURL(attached.file)
    #expect(try Data(contentsOf: copy) == Self.attachment)
    #expect(try await engine.draft(draft.id)?.attachments.map(\.id) == [attached.id])
    await #expect(throws: ComposeError.attachmentNotAFile(path: rig.url.path)) {
      try await engine.addAttachment(rig.url, to: draft.id)
    }

    try await engine.removeAttachment(attached.id, from: draft.id)
    #expect(try await engine.draft(draft.id)?.attachments == [])
    #expect(!FileManager.default.fileExists(atPath: copy.path))

    _ = try await engine.addAttachment(try rig.file("again.bin", Self.attachment), to: draft.id)
    #expect(rig.outgoingFiles(of: rig.alice).count == 1)
    try await engine.discardDraft(draft.id)
    #expect(try await engine.draft(draft.id) == nil)
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)
    #expect(try await engine.drafts(of: rig.bob.id).map(\.id) == [other.id])
    await #expect(throws: OutgoingMailError.draftNotFound(draft.id)) {
      try await engine.sendDraft(draft.id)
    }

    // The observation saw the changes; its newest list is empty again.
    var last: [Draft]? = nil
    while let list = try await updates.next() {
      last = list
      if list.isEmpty { break }
    }
    #expect(last == [])
  }

  @Test func aReplyAndAReplyToAllCarryTheThreadAndTheQuote() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let original = try await rig.message(1, of: rig.alice, in: engine)

    let reply = try await engine.createReply(to: original, text: "Yes.")
    #expect(reply.accountID == rig.alice.id)
    #expect(reply.content.kind == .reply)
    #expect(reply.content.originalMessage == original)
    #expect(reply.content.to == [EmailAddress(name: "Bob", address: "bob@example.test")])
    #expect(reply.content.cc == [])
    #expect(reply.content.subject == "Re: Plans")
    #expect(reply.content.inReplyTo == "plans@example.test")
    #expect(reply.content.references == ["earlier@example.test", "plans@example.test"])
    #expect(reply.content.text.hasPrefix("Yes.\n"))
    #expect(reply.content.text.contains("> Shall we meet?"))

    let all = try await engine.createReply(to: original, all: true)
    #expect(all.content.kind == .replyAll)
    #expect(all.content.to == [EmailAddress(name: "Bob", address: "bob@example.test")])
    #expect(all.content.cc == [EmailAddress(name: "Carol", address: "carol@example.test")])
    #expect(try await engine.drafts(of: rig.alice.id).count == 2)
    #expect(try await engine.drafts(of: rig.bob.id).isEmpty)
  }

  /// A reply to a sender that cannot be written has no recipient: the draft is made, and
  /// sending it is refused, not crashed, with nothing queued.
  @Test func aReplyWithoutRecipientIsKeptAndRefused() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let reply = try await engine.createReply(
      to: try await rig.message(3, of: rig.alice, in: engine))
    #expect(reply.content.to == [])
    #expect(reply.content.cc == [])

    await #expect(throws: ComposeError.noRecipients) { try await engine.sendDraft(reply.id) }
    #expect(try await engine.draft(reply.id) == reply)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
    #expect(rig.aliceServer.submissions.isEmpty)
    await #expect(throws: ComposeError.noRecipients) {
      try await engine.send(from: rig.bob.id, to: [], text: "Nobody")
    }
    #expect(try await engine.outbox(of: rig.bob.id).isEmpty)
    #expect(try await engine.drafts(of: rig.bob.id).isEmpty)
  }

  @Test func aForwardCarriesTheOriginalsAttachments() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let forward = try await engine.createForward(
      of: try await rig.message(2, of: rig.alice, in: engine), text: "See these.")
    #expect(forward.content.kind == .forward)
    #expect(forward.content.subject == "Fwd: Files")
    #expect(forward.content.to == [])
    #expect(forward.content.text.hasPrefix("See these.\n"))
    #expect(forward.attachments.map(\.name) == ["data.bin", "notes.txt"])
    #expect(
      forward.attachments.map(\.mediaType) == [
        "application/octet-stream", "text/plain; charset=utf-8",
      ])
    let storage = try engine.outgoingStorage()
    #expect(
      try Data(contentsOf: storage.outgoingFileURL(forward.attachments[0].file))
        == MailEngineReadingTests.attachmentBytes)
    #expect(
      String(
        decoding: try Data(contentsOf: storage.outgoingFileURL(forward.attachments[1].file)),
        as: UTF8.self) == MailEngineReadingTests.attachmentText)

    _ = try await engine.updateDraft(
      forward.id, to: [EmailAddress(address: "dave@example.org")], cc: [], bcc: [],
      subject: forward.content.subject, text: forward.content.text)
    #expect(try await engine.sendDraft(forward.id).outcome == .sent)
    let sent = Self.text(try #require(rig.aliceServer.acceptedSubmissions.first))
    #expect(sent.contains("filename=\"data.bin\""))
    #expect(sent.contains("filename=\"notes.txt\""))
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)
  }

  /// A forward of a message whose body is not on the device fetches it; offline it fails, and
  /// makes no draft rather than one without the attachments.
  @Test func aForwardOfABodyNotOnTheDeviceFetchesItOrFails() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp(age: 400)
    let engine = try rig.engine()
    let message = try await rig.message(2, of: rig.alice, in: engine)
    #expect(try await engine.database.message(message)?.bodyState != .downloaded)

    rig.aliceServer.failNext(
      .fetchBody, with: MailProviderError(.transient, "offline", sessionEnded: true))
    await #expect {
      try await engine.createForward(of: message)
    } throws: { ($0 as? BodyFetchError)?.kind == .notAvailableOffline }
    #expect(try await engine.drafts(of: rig.alice.id).isEmpty)
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)

    let forward = try await engine.createForward(of: message)
    #expect(forward.attachments.map(\.name) == ["data.bin", "notes.txt"])
  }

  // MARK: 2. Sending

  /// An engine that does not sync sends at once: the reply reaches the server without its Bcc,
  /// dated in UTC, in its thread; its Sent copy (with the Bcc) is appended; the original is
  /// marked answered; the draft and its attachment's file are gone.
  @Test func aDraftIsQueuedInPlaceOfItselfAndSent() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let original = try await rig.message(1, of: rig.alice, in: engine)
    let reply = try await engine.createReply(to: original)
    let draft = try await engine.updateDraft(
      reply.id, to: reply.content.to + [EmailAddress(address: "BOB@example.test")], cc: [],
      bcc: [EmailAddress(address: "dave@example.org")], subject: reply.content.subject,
      text: "Yes.\n\n" + reply.content.text)
    let attached = try await engine.addAttachment(
      try rig.file("plan.bin", Self.attachment), to: draft.id)
    #expect(rig.outgoingFiles(of: rig.alice) == ["\(attached.file.name).outgoing"])
    let sentBefore = Self.messageIDs(in: "Sent", on: rig.aliceServer).count

    let result = try await engine.sendDraft(draft.id)

    #expect(result.outcome == .sent)
    #expect(try await engine.draft(draft.id) == nil)
    #expect(try await engine.drafts(of: rig.alice.id).isEmpty)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
    let submission = try #require(rig.aliceServer.acceptedSubmissions.first)
    #expect(rig.aliceServer.submissions.count == 1)
    #expect(submission.envelope.sender == "alice@example.test")
    #expect(submission.envelope.recipients == ["bob@example.test", "dave@example.org"])
    let text = Self.text(submission)
    #expect(!text.contains("Bcc:"))
    #expect(!text.contains("dave@example.org"))
    #expect(text.contains("From: alice <alice@example.test>\r\n"))
    #expect(text.contains("In-Reply-To: <plans@example.test>\r\n"))
    #expect(text.contains("References: <earlier@example.test> <plans@example.test>\r\n"))
    let date = try #require(text.split(separator: "\r\n").first { $0.hasPrefix("Date: ") })
    #expect(date.hasSuffix(" +0000"))
    #expect(text.contains("filename=\"plan.bin\""))
    // The Sent copy, with the Bcc, once.
    let messageID = try #require(Self.messageID(of: submission))
    let sentIDs = Self.messageIDs(in: "Sent", on: rig.aliceServer)
    #expect(sentIDs.count == sentBefore + 1)
    #expect(sentIDs.filter { $0 == messageID }.count == 1)
    let copyUID = try #require(
      rig.aliceServer.uids(in: "Sent").ascending.first {
        rig.aliceServer.header(uid: $0, in: "Sent")?.messageIDHeader == messageID
      })
    let copy = String(
      decoding: try #require(rig.aliceServer.body(uid: copyUID, in: "Sent")), as: UTF8.self)
    #expect(copy.contains("Bcc: dave@example.org"))
    #expect(rig.aliceServer.header(uid: 1, in: "INBOX")?.flags.contains(.answered) == true)
    #expect(!rig.outgoingFiles(of: rig.alice).contains("\(attached.file.name).outgoing"))
    // Nothing on the other account.
    #expect(rig.bobServer.submissions.isEmpty)
  }

  /// The message is checked against the outgoing server's size limit before it is queued: the
  /// error names both, and the draft stays as it was.
  @Test func aMessageOverTheSizeLimitIsRefusedBeforeItIsQueued() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    try await engine.database.setOutgoingSizeLimit(2_000, for: rig.alice.id)
    let draft = try await engine.createDraft(
      for: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Big",
      text: "Attached.")
    _ = try await engine.addAttachment(try rig.file("big.bin", Self.attachment), to: draft.id)
    let stored = try await engine.draft(draft.id)

    var refusal: ComposeError?
    do {
      _ = try await engine.sendDraft(draft.id)
    } catch let error as ComposeError {
      refusal = error
    }
    guard case .tooLarge(let size, let limit) = refusal else {
      Issue.record("not refused for its size: \(String(describing: refusal))")
      return
    }
    #expect(limit == 2_000)
    #expect(size > 4_000)
    #expect(refusal?.description.contains("2000 bytes") == true)
    #expect(refusal?.description.contains("(\(size) bytes)") == true)
    #expect(try await engine.draft(draft.id) == stored)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
    #expect(rig.aliceServer.submissions.isEmpty)
    #expect(rig.outgoingFiles(of: rig.alice).count == 1)

    // The other account has no limit recorded: the same message goes.
    let result = try await engine.send(
      from: rig.bob.id, to: [EmailAddress(address: "x@example.org")], subject: "Big",
      text: "Attached.",
      attachments: [OutgoingAttachment(file: try rig.file("big2.bin", Self.attachment))])
    #expect(result.outcome == .sent)
  }

  /// Queueing the message and deleting its draft are one step: when the step fails (the
  /// process dies in it), the draft is still there, whole, and nothing is queued.
  @Test func queueingAndDeletingTheDraftAreOneStep() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let draft = try await engine.createDraft(
      for: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Once",
      text: "Hello.")
    let attached = try await engine.addAttachment(
      try rig.file("a.bin", Self.attachment), to: draft.id)
    let stored = try await engine.draft(draft.id)
    engine.database.outboxTestHook.withLock {
      $0 = { if $0 == .queue { throw SimulatedCrash() } }
    }

    await #expect(throws: SimulatedCrash.self) { try await engine.sendDraft(draft.id) }

    engine.database.outboxTestHook.withLock { $0 = nil }
    #expect(try await engine.draft(draft.id) == stored)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
    #expect(rig.aliceServer.submissions.isEmpty)
    try await engine.outgoingStorage().collectOutgoingFiles(account: rig.alice.id)
    #expect(rig.outgoingFiles(of: rig.alice) == ["\(attached.file.name).outgoing"])

    // Sent once it can be: the draft is gone, never left beside the queued message.
    #expect(try await engine.sendDraft(draft.id).outcome == .sent)
    #expect(try await engine.draft(draft.id) == nil)
    #expect(rig.aliceServer.acceptedSubmissions.count == 1)
  }

  /// A message composed in one call is sent without a draft, from the account's own address.
  @Test func aMessageComposedInOneCallLeavesNoDraft() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let result = try await engine.send(
      from: rig.bob.id, to: [EmailAddress(name: "Carol", address: " carol@example.test ")],
      cc: [EmailAddress(address: "carol@EXAMPLE.test")], subject: "Direct", text: "Hi.",
      attachments: [OutgoingAttachment(file: try rig.file("c.bin", Self.attachment))])
    #expect(result.outcome == .sent)
    #expect(try await engine.drafts(of: rig.bob.id).isEmpty)
    #expect(try await engine.outbox(of: rig.bob.id).isEmpty)
    let submission = try #require(rig.bobServer.acceptedSubmissions.first)
    #expect(submission.envelope.sender == "bob@example.test")
    #expect(submission.envelope.recipients == ["carol@example.test"])
    #expect(Self.text(submission).contains("From: Bob Builder <bob@example.test>\r\n"))
    #expect(rig.aliceServer.submissions.isEmpty)
    #expect(rig.outgoingFiles(of: rig.bob).isEmpty)
  }

  /// One account's failure does not hold another's message: Alice's waits with its failure,
  /// Bob's goes; Alice's goes when sent again.
  @Test func oneAccountWaitsWhileTheOtherSends() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    rig.aliceServer.scriptSubmissionNext(Self.waits(), server: nil)

    let alice = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "A", text: "a")
    let bob = try await engine.send(
      from: rig.bob.id, to: [EmailAddress(address: "x@example.org")], subject: "B", text: "b")

    let waiting = try #require(Self.entry(alice.outcome))
    guard case .inOutbox = alice.outcome else {
      Issue.record("not in the outbox: \(alice.outcome)")
      return
    }
    #expect(waiting.state == .waiting)
    #expect(waiting.lastError?.reason == .noAnswer)
    #expect(waiting.retryAfter != nil)
    #expect(bob.outcome == .sent)
    #expect(rig.bobServer.acceptedSubmissions.count == 1)
    #expect(try await engine.outbox(of: rig.alice.id).map(\.id) == [alice.entry])

    #expect(try await engine.sendAgain(alice.entry).outcome == .sent)
    #expect(rig.aliceServer.acceptedSubmissions.count == 1)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
  }

  /// A refused address returns the message as a draft with the reason; restored, it has its
  /// text and attachments back, and goes once corrected.
  @Test func aRefusedAddressReturnsTheMessageAsADraft() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    rig.aliceServer.scriptSubmissionNext(
      .notSent(
        OutgoingFailure(
          .recipientRefused(address: "nobody@example.org", temporary: false),
          serverText: "550 5.1.1 no such user", detail: "the server refused a recipient")))
    let draft = try await engine.createDraft(
      for: rig.alice.id, to: [EmailAddress(address: "nobody@example.org")],
      bcc: [EmailAddress(address: "dave@example.org")], subject: "Back", text: "Come back.")
    _ = try await engine.addAttachment(try rig.file("r.bin", Self.attachment), to: draft.id)

    let result = try await engine.sendDraft(draft.id)

    guard case .returned(let returned) = result.outcome else {
      Issue.record("not returned: \(result.outcome)")
      return
    }
    #expect(returned.returned?.reason.reason == .recipientRefused)
    #expect(returned.returned?.reason.address == "nobody@example.org")
    #expect(returned.returned?.file != nil)
    #expect(returned.content.bcc == [EmailAddress(address: "dave@example.org")])
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)

    let restored = try await engine.restoreReturnedMessage(returned.id)
    #expect(restored.content.text == "Come back.\n")
    #expect(restored.attachments.map(\.name) == ["r.bin"])
    #expect(
      try Data(contentsOf: engine.outgoingStorage().outgoingFileURL(restored.attachments[0].file))
        == Self.attachment)
    #expect(restored.returned?.file == nil)
    #expect(restored.returned?.reason.address == "nobody@example.org")
    #expect(rig.outgoingFiles(of: rig.alice).count == 1)

    _ = try await engine.updateDraft(
      restored.id, to: [EmailAddress(address: "somebody@example.org")], cc: [],
      bcc: restored.content.bcc, subject: restored.content.subject, text: restored.content.text)
    #expect(try await engine.sendDraft(restored.id).outcome == .sent)
    #expect(
      rig.aliceServer.acceptedSubmissions.last?.envelope.recipients == [
        "somebody@example.org", "dave@example.org",
      ])
  }

  /// A returned message sent without being opened first is sent as it holds it.
  @Test func aReturnedMessageIsSentAsItHoldsIt() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    rig.bobServer.scriptSubmissionNext(
      .notSent(
        OutgoingFailure(
          .refused(temporary: false), serverText: "554 no", detail: "the server refused it")))
    let result = try await engine.send(
      from: rig.bob.id, to: [EmailAddress(address: "x@example.org")], subject: "Again",
      text: "Same text.")
    guard case .returned(let returned) = result.outcome else {
      Issue.record("not returned: \(result.outcome)")
      return
    }
    #expect(try await engine.sendDraft(returned.id).outcome == .sent)
    let sent = Self.text(try #require(rig.bobServer.acceptedSubmissions.first))
    #expect(sent.contains("Same text."))
    #expect(try await engine.drafts(of: rig.bob.id).isEmpty)
  }

  /// In a process that syncs the account, its sync sends the message.
  @Test func aSyncingEngineSendsThroughItsSync() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    try await engine.start()
    let draft = try await engine.createDraft(
      for: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Synced",
      text: "Hello.")

    let result = try await engine.sendDraft(draft.id)

    switch result.outcome {
    case .sent: break
    case .inOutbox(let entry): #expect(entry.lastError == nil)
    default: Issue.record("unexpected: \(result.outcome)")
    }
    for try await outbox in engine.outboxUpdates(of: rig.alice.id) where outbox.isEmpty { break }
    #expect(rig.aliceServer.acceptedSubmissions.count == 1)
    #expect(try await engine.draft(draft.id) == nil)
    await engine.stop()
  }

  // MARK: 2a. A send cut short

  /// `onQueued` names the message's entry and Message-ID once it is queued, before it is sent:
  /// a send cancelled while it is sent asks what became of its own message by that entry.
  @Test func theQueuedMessageIsNamedBeforeItIsSent() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let named = Mutex<[QueuedMessage]>([])
    let to = [EmailAddress(address: "x@example.org")]

    // Sent: named once, as the result names it.
    let draft = try await engine.createDraft(for: rig.alice.id, to: to, subject: "S", text: "s")
    let sent = try await engine.sendDraft(
      draft.id, onQueued: { m in named.withLock { $0.append(m) } })
    #expect(sent.outcome == .sent)
    #expect(
      named.withLock { $0 }
        == [QueuedMessage(entry: sent.entry, messageID: sent.messageID, account: rig.alice.id)])

    // Nothing queued: not called.
    named.withLock { $0 = [] }
    await #expect(throws: ComposeError.noRecipients) {
      try await engine.send(
        from: rig.bob.id, to: [], text: "-", onQueued: { m in named.withLock { $0.append(m) } })
    }
    #expect(named.withLock { $0 }.isEmpty)

    // Cut short while the server is given the message: the entry is known already.
    rig.bobServer.hangNext(.submit)
    let running = Task {
      try await engine.send(
        from: rig.bob.id, to: to, subject: "Cut", text: "c",
        onQueued: { m in named.withLock { $0.append(m) } })
    }
    await rig.bobServer.waitForHangingCalls(1)
    let queued = try #require(named.withLock { $0.first })
    #expect(queued.account == rig.bob.id)
    #expect(try await engine.outboxEntry(queued.entry)?.message.messageIDHeader == queued.messageID)
    running.cancel()
    _ = try? await running.value
    #expect(named.withLock { $0.count } == 1)
    guard case .inOutbox(let entry) = try await engine.sendOutcome(of: queued.entry) else {
      Issue.record("not in the outbox")
      return
    }
    #expect(entry.id == queued.entry)
    #expect(entry.state.isUnsent)
    #expect(rig.bobServer.acceptedSubmissions.isEmpty)
  }

  /// `sendOutcome(of:)` tells each way an entry can end, by the entry alone: never another
  /// message's fate, even one with the same subject.
  @Test func theOutcomeOfAnEntryIsToldByTheEntryAlone() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let to = [EmailAddress(address: "x@example.org")]
    func refusal() -> SubmissionOutcome {
      .notSent(
        OutgoingFailure(
          .refused(temporary: false), serverText: "554 no", detail: "the server refused it"))
    }

    // Sent by this engine.
    let sent = try await engine.send(from: rig.alice.id, to: to, subject: "Same", text: "1")
    #expect(try await engine.sendOutcome(of: sent.entry) == .sent)

    // Still in the outbox, waiting.
    rig.aliceServer.scriptSubmissionNext(Self.waits(), server: nil)
    let waiting = try await engine.send(from: rig.alice.id, to: to, subject: "Same", text: "2")
    guard case .inOutbox(let entry) = try await engine.sendOutcome(of: waiting.entry) else {
      Issue.record("not in the outbox")
      return
    }
    #expect(entry.id == waiting.entry && entry.state == .waiting)

    // Returned: each entry its own draft, though both have the same subject.
    rig.bobServer.scriptSubmissionNext(refusal())
    let first = try await engine.send(from: rig.bob.id, to: to, subject: "Same", text: "3")
    rig.bobServer.scriptSubmissionNext(refusal())
    let second = try await engine.send(from: rig.bob.id, to: to, subject: "Same", text: "4")
    guard case .returned(let firstDraft) = first.outcome,
      case .returned(let secondDraft) = second.outcome
    else {
      Issue.record("not returned: \(first.outcome), \(second.outcome)")
      return
    }
    #expect(firstDraft.id != secondDraft.id)
    #expect(try await engine.sendOutcome(of: first.entry) == .returned(firstDraft))
    #expect(try await engine.sendOutcome(of: second.entry) == .returned(secondDraft))

    // Taken back by the user: the draft it became.
    rig.aliceServer.scriptSubmissionNext(Self.waits(), server: nil)
    let taken = try await engine.send(from: rig.alice.id, to: to, subject: "Same", text: "5")
    let back = try await engine.returnToDrafts(taken.entry)
    guard case .returned(let draft) = try await engine.sendOutcome(of: taken.entry) else {
      Issue.record("not returned")
      return
    }
    #expect(draft.id == back.id)

    // Gone otherwise: discarded, sent by another engine (another process), or never known.
    try await engine.discardFromOutbox(waiting.entry)
    #expect(try await engine.sendOutcome(of: waiting.entry) == .noLongerInOutbox)
    let other = try rig.engine()
    let elsewhere = try await other.send(from: rig.alice.id, to: to, subject: "Same", text: "6")
    #expect(elsewhere.outcome == .sent)
    #expect(try await other.sendOutcome(of: elsewhere.entry) == .sent)
    #expect(try await engine.sendOutcome(of: elsewhere.entry) == .noLongerInOutbox)
    #expect(
      try await engine.sendOutcome(of: OutboxEntryID(rawValue: 999_999)) == .noLongerInOutbox)
  }

  // MARK: 3. The outbox

  @Test func aMessageThatMayHaveBeenSentIsMarkedSentSentAgainOrDiscarded() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let original = try await rig.message(1, of: rig.alice, in: engine)
    let sentBefore = Self.messageIDs(in: "Sent", on: rig.aliceServer).count

    // Marked sent: its Sent copy is filed, and the original marked answered.
    rig.aliceServer.scriptSubmissionNext(Self.lostAnswer)
    let reply = try await engine.createReply(to: original, text: "Maybe.")
    let first = try await engine.sendDraft(reply.id)
    #expect(Self.entry(first.outcome)?.state == .mayHaveBeenSent)
    #expect(Self.entry(first.outcome)?.lastError?.reason == .answerLost)
    #expect(rig.aliceServer.header(uid: 1, in: "INBOX")?.flags.contains(.answered) == false)
    let delivery = try await engine.markAsSent(first.entry)
    #expect(delivery == .sent(undone: []))
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
    #expect(Self.messageIDs(in: "Sent", on: rig.aliceServer).count == sentBefore + 1)
    #expect(rig.aliceServer.header(uid: 1, in: "INBOX")?.flags.contains(.answered) == true)

    // Sent again: submitted a second time.
    rig.aliceServer.scriptSubmissionNext(Self.lostAnswer)
    let second = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Two",
      text: "2")
    #expect(Self.entry(second.outcome)?.state == .mayHaveBeenSent)
    #expect(try await engine.sendAgain(second.entry).outcome == .sent)
    #expect(rig.aliceServer.submissions.count == 3)

    // Discarded: gone with its file.
    rig.aliceServer.scriptSubmissionNext(Self.lostAnswer)
    let third = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Three",
      text: "3")
    #expect(Self.entry(third.outcome)?.state == .mayHaveBeenSent)
    try await engine.discardFromOutbox(third.entry)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)
    await #expect(throws: OutgoingMailError.outboxEntryNotFound(third.entry)) {
      try await engine.sendAgain(third.entry)
    }
  }

  /// A message waiting for its next attempt is taken back into the drafts, whole.
  @Test func aWaitingMessageIsTakenBackIntoTheDrafts() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    rig.bobServer.scriptSubmissionNext(Self.waits(), server: nil)
    let draft = try await engine.createDraft(
      for: rig.bob.id, to: [EmailAddress(address: "x@example.org")], subject: "Wait",
      text: "Later.")
    _ = try await engine.addAttachment(try rig.file("w.bin", Self.attachment), to: draft.id)
    let result = try await engine.sendDraft(draft.id)
    #expect(Self.entry(result.outcome)?.state == .waiting)

    let back = try await engine.returnToDrafts(result.entry)

    #expect(back.accountID == rig.bob.id)
    #expect(back.content.text == "Later.\n")
    #expect(back.content.subject == "Wait")
    #expect(back.attachments.map(\.name) == ["w.bin"])
    #expect(back.returned?.reason.reason == .takenBack)
    #expect(try await engine.outbox(of: rig.bob.id).isEmpty)
    #expect(rig.outgoingFiles(of: rig.bob).count == 1)
  }

  // MARK: 4. Sent settings and copies

  @Test func theSentCopyFollowsTheAccountsMode() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let sent = try #require(
      try await engine.database.mailboxes(of: rig.alice.id).first { $0.mailbox.path == "Sent" })
    #expect(try await engine.sentSettings(of: rig.alice.id).sentMailbox == sent.id)
    #expect(try await engine.sentCopyMode(of: rig.alice.id) == .append)
    rig.bobServer.setFilesSentMessagesItself(true)
    #expect(try await engine.sentCopyMode(of: rig.bob.id) == .providerFiles)

    try await engine.setSentCopyMode(SentCopyMode.none, for: rig.alice.id)
    #expect(try await engine.sentSettings(of: rig.alice.id).copyMode == SentCopyMode.none)
    #expect(try await engine.sentCopyMode(of: rig.alice.id) == .none)
    let before = Self.messageIDs(in: "Sent", on: rig.aliceServer).count
    let result = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "No copy",
      text: "-")
    #expect(result.outcome == .sent)
    #expect(Self.messageIDs(in: "Sent", on: rig.aliceServer).count == before)
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)

    // Bob's provider files the copy: none appended by the engine.
    let bobBefore = Self.messageIDs(in: "Sent", on: rig.bobServer).count
    _ = try await engine.send(
      from: rig.bob.id, to: [EmailAddress(address: "x@example.org")], subject: "Filed",
      text: "-")
    #expect(rig.bobServer.acceptedSubmissions.count == 1)
    #expect(
      !rig.bobServer.calls.contains { if case .appendMessage = $0 { true } else { false } })
    #expect(Self.messageIDs(in: "Sent", on: rig.bobServer).count == bobBefore)
  }

  /// Without a Sent mailbox, a sent message's copy waits; choosing the mailbox files it.
  @Test func aCopyWaitsForTheChosenSentMailbox() async throws {
    let mailboxes = FakeMailServer.standardMailboxes.map {
      $0.path == "Sent" ? FakeMailServer.mailbox("Sent") : $0
    }
    let rig = Rig(mailboxes: mailboxes)
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    #expect(try await engine.sentSettings(of: rig.alice.id).sentMailbox == nil)

    let result = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Waits",
      text: "-")
    #expect(result.outcome == .sent)
    #expect(try await engine.outbox(of: rig.alice.id).map(\.state) == [.sentCopyWaiting])
    #expect(Self.messageIDs(in: "Sent", on: rig.aliceServer).isEmpty)

    let sent = try #require(
      try await engine.database.mailboxes(of: rig.alice.id).first { $0.mailbox.path == "Sent" })
    try await engine.setSentMailbox(sent.id, for: rig.alice.id)

    #expect(try await engine.sentSettings(of: rig.alice.id).chosenMailbox == sent.id)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
    #expect(Self.messageIDs(in: "Sent", on: rig.aliceServer).count == 1)
    #expect(rig.bobServer.calls.isEmpty || rig.bobServer.submissions.isEmpty)
  }

  /// A Sent copy the server refused is kept on this device; it can be tried again or discarded.
  @Test func aKeptSentCopyIsTriedAgainOrDiscarded() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let quota = MailProviderError(.permanent, "NO [OVERQUOTA] Quota exceeded", sessionEnded: false)
    rig.aliceServer.failNext(.appendMessage, with: quota)
    let first = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Kept",
      text: "-")
    #expect(first.outcome == .sent)
    var kept = try await engine.sentCopiesKeptOnDevice(of: rig.alice.id)
    #expect(kept.map(\.subject) == ["Kept"])
    #expect(kept.first?.reason == .refused)
    var updates = engine.keptSentCopyUpdates(of: rig.alice.id).makeAsyncIterator()
    #expect(try await updates.next()?.map(\.id) == kept.map(\.id))

    #expect(try await engine.retrySentCopy(kept[0].id) == .sent(undone: []))
    #expect(try await engine.sentCopiesKeptOnDevice(of: rig.alice.id).isEmpty)
    #expect(Self.messageIDs(in: "Sent", on: rig.aliceServer).count == 1)

    rig.aliceServer.failNext(.appendMessage, with: quota)
    _ = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Dropped",
      text: "-")
    kept = try await engine.sentCopiesKeptOnDevice(of: rig.alice.id)
    #expect(kept.map(\.subject) == ["Dropped"])
    try await engine.discardKeptSentCopy(kept[0].id)
    #expect(try await engine.sentCopiesKeptOnDevice(of: rig.alice.id).isEmpty)
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)
    await #expect(throws: OutgoingMailError.sentCopyNotKept(kept[0].id)) {
      try await engine.retrySentCopy(kept[0].id)
    }
  }

  // MARK: 5. Removing an account

  @Test func anAccountWithUnsentMailIsRemovedOnlyWhenTheUserDiscardsIt() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    rig.aliceServer.scriptSubmissionNext(Self.waits(), server: nil)
    let unsent = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Unsent",
      text: "-")
    #expect(Self.entry(unsent.outcome)?.state == .waiting)
    let draft = try await engine.createDraft(for: rig.alice.id, subject: "Draft")
    _ = try await engine.addAttachment(try rig.file("d.bin", Self.attachment), to: draft.id)
    let bobDraft = try await engine.createDraft(for: rig.bob.id, subject: "Bob's")
    #expect(rig.outgoingFiles(of: rig.alice).count == 2)

    await #expect(throws: OutgoingMailError.unsentMail(rig.alice.id, count: 1)) {
      try await engine.removeAccount(rig.alice.id)
    }
    #expect(try await engine.accounts().map(\.id) == [rig.alice.id, rig.bob.id])
    #expect(try await engine.draft(draft.id) != nil)
    #expect(try await engine.outbox(of: rig.alice.id).count == 1)

    try await engine.removeAccount(rig.alice.id, discardingUnsentMail: true)

    #expect(try await engine.accounts().map(\.id) == [rig.bob.id])
    #expect(try await engine.draft(draft.id) == nil)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
    #expect(!rig.accountDirectoryExists(rig.alice))
    #expect(try await rig.credentials.secret(for: rig.alice.id) == nil)
    #expect(try await engine.draft(bobDraft.id) != nil)

    // Without unsent mail, the default removes.
    try await engine.removeAccount(rig.bob.id)
    #expect(try await engine.accounts().isEmpty)
  }

  // MARK: 6. The hold on sending

  /// A failure that needs the user holds the account's sending; the other account sends, and
  /// the user's "try again" releases the hold and sends.
  @Test func aHoldIsReleasedWhenTheUserTriesAgain() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    rig.aliceServer.scriptSubmissionNext(
      .notSent(OutgoingFailure(.authenticationRejected, detail: "535 bad password")),
      server: nil)
    let held = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Held",
      text: "-")
    let entry = try #require(Self.entry(held.outcome))
    #expect(entry.accountHold?.failure.reason == .authenticationRejected)
    #expect(try await engine.sentSettings(of: rig.alice.id).hold != nil)

    // Still held: a new message waits too, while the other account sends.
    let second = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "y@example.org")], subject: "Held too",
      text: "-")
    #expect(Self.entry(second.outcome)?.accountHold != nil)
    #expect(rig.aliceServer.submissions.count == 1)
    let bob = try await engine.send(
      from: rig.bob.id, to: [EmailAddress(address: "x@example.org")], subject: "Free", text: "-")
    #expect(bob.outcome == .sent)

    let outcomes = try await engine.retrySending(of: rig.alice.id)

    #expect(outcomes == [held.entry: .sent, second.entry: .sent])
    #expect(try await engine.sentSettings(of: rig.alice.id).hold == nil)
    #expect(rig.aliceServer.acceptedSubmissions.count == 2)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
  }
}
