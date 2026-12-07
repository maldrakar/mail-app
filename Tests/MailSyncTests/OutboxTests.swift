import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailSync

// MARK: - Support

/// An engine with a bodies directory, whose accounts' outboxes the tests fill as the composer
/// does (a file written, then the entry queued).
private struct Outboxes {
  let harness: Harness
  let bodies: BodyStore
  let folder: BodiesFolder

  init(
    policy: SyncPolicy = .testing, database: MailDatabase? = nil,
    folder: BodiesFolder = BodiesFolder()
  ) throws {
    harness = try Harness(policy: policy, database: database, bodiesDirectory: folder.url)
    bodies = BodyStore(directory: folder.url, database: harness.database)
    self.folder = folder
  }

  var database: MailDatabase { harness.database }
  var clock: ManualSyncClock { harness.clock }

  /// Adds an account on `server` and syncs it once, so it knows its mailboxes.
  func account(_ name: String, _ server: FakeMailServer, id: AccountID = AccountID())
    async throws -> Account
  {
    let account = try await harness.addAccount(name, server: server, id: id)
    try await harness.syncOnce(account)
    return account
  }

  func syncer(_ account: Account) async throws -> AccountSyncer {
    try #require(await harness.engine.syncer(account.id))
  }

  /// Queues a message of `account` with `subject` (also its Message-ID's local part).
  @discardableResult
  func queue(
    _ account: Account, _ subject: String, recipients: [String] = ["friend@example.org"],
    kind: DraftKind = .new, original: MessageID? = nil, at date: Date? = nil
  ) async throws -> OutboxEntryID {
    let messageID = Self.messageID(subject)
    let message = OutboxMessage(
      kind: kind, sender: account.emailAddress, recipients: recipients,
      messageIDHeader: messageID, date: clock.now,
      from: [EmailAddress(address: account.emailAddress)],
      to: recipients.map { EmailAddress(address: $0) }, subject: subject,
      originalMessage: original)
    let bytes = Data(
      ("Message-ID: \(messageID)\r\nSubject: \(subject)\r\nFrom: \(account.emailAddress)\r\n"
        + "To: \(recipients.joined(separator: ", "))\r\n\r\nHello.\r\n").utf8)
    let database = database
    let queuedAt = date ?? clock.now
    return try await bodies.storeOutgoingFiles([.data(bytes)], of: account.id) { files in
      try await database.queueOutgoing(message, file: files[0], of: account.id, at: queuedAt)
    }
  }

  static func messageID(_ subject: String) -> String { "<\(subject)@example.test>" }

  func entry(_ id: OutboxEntryID, of account: Account) async throws -> OutboxEntry {
    try #require(try await database.outbox(of: account.id).first { $0.id == id })
  }

  func outbox(_ account: Account) -> OutboxStatus {
    harness.engine.status.accounts[account.id]?.outbox ?? OutboxStatus()
  }

  /// The returned message with `subject`, as the drafts have it.
  func returned(_ account: Account, _ subject: String) async throws -> ReturnedMessage? {
    try await database.drafts(of: account.id).first { $0.content.subject == subject }?.returned
  }

  /// The stored messages of the mailbox at `path`.
  func stored(_ account: Account, _ path: String) async throws -> [Message] {
    let mailbox = try #require(
      try await database.mailboxes(of: account.id).first { $0.mailbox.path == path }
    ).id
    return try await database.messages(in: mailbox, limit: 1000).messages
  }

  func remove() { folder.remove() }
}

/// A server with the standard mailboxes and a message in its inbox.
private func outboxServer(mailboxes: [ProviderMailbox] = FakeMailServer.standardMailboxes)
  -> FakeMailServer
{
  let server = FakeMailServer(mailboxes: mailboxes)
  server.appendMessages(1, to: "INBOX")
  return server
}

/// The subjects of a server's submissions (all, or only those it accepted), in order.
private func subjects(_ submissions: [FakeMailServer.Submission]) -> [String] {
  submissions.map { submission in
    let text = String(decoding: submission.content ?? Data(), as: UTF8.self)
    let line = text.split(separator: "\r\n").first { $0.hasPrefix("Subject: ") }
    return line.map { String($0.dropFirst("Subject: ".count)) } ?? "-"
  }
}

/// How many copies with `subject`'s Message-ID the mailbox at `path` holds on the server.
private func copies(_ subject: String, in path: String, on server: FakeMailServer) -> Int {
  server.uids(in: path).ascending.filter {
    server.header(uid: $0, in: path)?.messageIDHeader == Outboxes.messageID(subject)
  }.count
}

private func appends(_ server: FakeMailServer) -> Int {
  server.calls.filter { if case .appendMessage = $0 { true } else { false } }.count
}

private func noAnswer(_ kind: OutgoingFailure.NoAnswer) -> SubmissionOutcome {
  .notSent(OutgoingFailure(.noAnswer(kind), detail: "no answer from the server (\(kind))"))
}

private let lostAnswer = SubmissionOutcome.mayHaveBeenAccepted(
  OutgoingFailure(.noAnswer(.connectionLost), detail: "the connection was lost after the end"))

private func refusedForNow(_ text: String) -> SubmissionOutcome {
  .notSent(
    OutgoingFailure(
      .refused(temporary: true), serverText: text, detail: "the server refused it for now"))
}

// MARK: - Tests

@Suite(.timeLimit(.minutes(1)))
struct OutboxTests {
  /// Rule 1: each account's outbox goes oldest first, before the pass (the first submission
  /// comes before the pass lists the mailboxes), and its Sent copies are appended through the
  /// queue with their UIDs (UIDPLUS).
  @Test func eachAccountSendsItsOutboxOldestFirstBeforeThePass() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    // Queued one after the other, the two accounts interleaved.
    for (alices, bobs) in [("a1", "b1"), ("a2", "b2")] {
      try await rig.queue(alice, alices)
      try await rig.queue(bob, bobs)
    }
    try await rig.queue(alice, "a3")
    let callsBefore = serverA.calls.count

    try await rig.harness.syncOnce(alice)
    try await rig.harness.syncOnce(bob)

    #expect(subjects(serverA.submissions) == ["a1", "a2", "a3"])
    #expect(subjects(serverB.submissions) == ["b1", "b2"])
    let calls = Array(serverA.calls.dropFirst(callsBefore))
    let firstSubmit = try #require(
      calls.firstIndex { if case .submit = $0 { true } else { false } })
    let firstList = try #require(calls.firstIndex(of: .listMailboxes))
    #expect(firstSubmit < firstList)
    for subject in ["a1", "a2", "a3"] { #expect(copies(subject, in: "Sent", on: serverA) == 1) }
    for subject in ["b1", "b2"] { #expect(copies(subject, in: "Sent", on: serverB) == 1) }
    // The local copies are the server's messages now.
    let sent = try await rig.stored(alice, "Sent")
    #expect(sent.count == 3)
    #expect(sent.allSatisfy { $0.uid != nil })
    #expect(try await rig.database.pendingOperations(of: alice.id).isEmpty)
    #expect(try await rig.database.outbox(of: alice.id).isEmpty)
    #expect(try await rig.database.outbox(of: bob.id).isEmpty)
  }

  /// Rule 1: a message queued while the loop waits between passes is sent at once when the
  /// engine is told; one queued by another process is found by the check of the queue.
  @Test func aMessageQueuedBetweenPassesIsSentAtOnce() async throws {
    var policy = SyncPolicy.testing
    policy.pendingOperationCheckInterval = .seconds(5)
    let rig = try Outboxes(policy: policy)
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.harness.addAccount("alice", server: serverA)
    let bob = try await rig.harness.addAccount("bob", server: serverB)
    await rig.harness.engine.start()
    await rig.harness.waitForPasses(alice, 1)
    await rig.harness.waitForPasses(bob, 1)

    try await rig.queue(alice, "now")
    await rig.harness.engine.sendPendingOperations(of: alice.id)
    await rig.harness.waitUntil { status in
      serverA.acceptedSubmissions.count == 1
        && status.accounts[alice.id]?.outbox.entries.isEmpty == true
    }
    #expect(serverA.acceptedSubmissions.count == 1)
    #expect(rig.harness.engine.status.accounts[alice.id]?.finishedPasses == 1)

    // Another process queues one: the next check finds it.
    try await rig.queue(bob, "elsewhere")
    await rig.clock.waitForSleepers(2)
    rig.clock.advance(by: .seconds(5))
    await rig.harness.waitUntil { status in
      serverB.acceptedSubmissions.count == 1
        && status.accounts[bob.id]?.outbox.entries.isEmpty == true
    }
    #expect(subjects(serverB.acceptedSubmissions) == ["elsewhere"])
    await rig.harness.engine.stop()
  }

  /// Rule 1: a message another process queues while the account's incoming side waits (for
  /// the user, or to retry a failed pass) is sent at the next check of the queue, without a
  /// pass: the incoming side stays as it was.
  @Test(arguments: [true, false])
  func aMessageQueuedElsewhereIsSentWhileTheIncomingSideWaits(heldForTheUser: Bool)
    async throws
  {
    var policy = SyncPolicy.testing
    policy.pendingOperationCheckInterval = .seconds(5)
    policy.retryBaseDelay = .seconds(600)
    policy.retryMaximumDelay = .seconds(600)
    let rig = try Outboxes(policy: policy)
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    serverA.failNext(
      .openSession,
      with: heldForTheUser
        ? MailProviderError(.authenticationRejected, "bad password", sessionEnded: true)
        : MailProviderError(.transient, "connection refused", sessionEnded: true))
    let alice = try await rig.harness.addAccount("alice", server: serverA)
    let bob = try await rig.harness.addAccount("bob", server: serverB)
    await rig.harness.engine.start()
    let waiting = await rig.harness.waitUntil { status in
      switch status.accounts[alice.id]?.activity {
      case .needsAttention: heldForTheUser
      case .waitingToRetry: !heldForTheUser
      default: false
      }
    }.accounts[alice.id]?.activity
    await rig.harness.waitForPasses(bob, 1)
    let sessions = serverA.calls.filter { $0 == .openSession }.count

    try await rig.queue(alice, "elsewhere")
    try await rig.queue(bob, "elsewhere too")
    await rig.clock.waitForSleepers(2)
    // The check wakes both accounts; each sends, then sleeps again.
    rig.clock.advance(by: .seconds(5))
    await rig.clock.waitForSleepers(2)
    let status = rig.harness.engine.status
    #expect(subjects(serverA.acceptedSubmissions) == ["elsewhere"])
    // Its Sent mailbox is not known yet (no pass ever succeeded): the copy waits for it.
    #expect(status.accounts[alice.id]?.outbox.entries.map(\.state) == [.sentCopyWaiting])
    #expect(status.accounts[bob.id]?.outbox.entries.isEmpty == true)
    #expect(subjects(serverB.acceptedSubmissions) == ["elsewhere too"])
    #expect(status.accounts[alice.id]?.activity == waiting)
    #expect(serverA.calls.filter { $0 == .openSession }.count == sessions)
    await rig.harness.engine.stop()
  }

  /// Rule 2: three days without an answer from the outgoing server (refused connections,
  /// timeouts, a secure connection that fails before any answer) return nothing and count
  /// nothing; the message waits, with sync's backoff and the last error shown; the other
  /// account sends meanwhile; once the server answers, the message goes, once.
  @Test func seventyTwoHoursOfflineReturnNothingAndTheMessageGoesOnceTheServerAnswers()
    async throws
  {
    var policy = SyncPolicy.testing
    policy.retryMaximumDelay = .seconds(60 * 60)
    let rig = try Outboxes(policy: policy)
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let (syncerA, syncerB) = (try await rig.syncer(alice), try await rig.syncer(bob))
    let start = rig.clock.now
    let id = try await rig.queue(alice, "patient")
    try await rig.queue(bob, "meanwhile")
    let kinds: [OutgoingFailure.NoAnswer] = [
      .connectFailed, .timedOut, .secureConnectionFailed, .connectionLost,
    ]

    var attempt = 0
    while rig.clock.now < start.addingTimeInterval(72 * 3600) {
      serverA.scriptSubmissionNext(noAnswer(kinds[attempt % kinds.count]), server: nil)
      try await syncerA.sendOutbox()
      attempt += 1
      let entry = try await rig.entry(id, of: alice)
      #expect(entry.state == .waiting)
      #expect(entry.failureCount == 0)
      #expect(entry.lastError?.reason == .noAnswer)
      let retryAfter = try #require(entry.retryAfter)
      #expect(
        retryAfter.timeIntervalSince(rig.clock.now)
          == policy.retryDelay(attempt: entry.attemptCount, random: 0))
      if attempt == 1 { try await syncerB.sendOutbox() }
      rig.clock.advance(to: retryAfter)
    }
    #expect(attempt > 70)
    #expect(try await rig.returned(alice, "patient") == nil)
    let waiting = rig.outbox(alice).waiting
    #expect(waiting.map(\.id) == [id])
    #expect(waiting.first?.lastError?.message.contains("no answer") == true)
    #expect(subjects(serverB.acceptedSubmissions) == ["meanwhile"])

    try await syncerA.sendOutbox()
    #expect(subjects(serverA.acceptedSubmissions) == ["patient"])
    #expect(try await rig.database.outbox(of: alice.id).isEmpty)
    #expect(rig.outbox(alice).entries.isEmpty)
  }

  /// Rule 3: a refusal for now counts; the message is returned at the refusal that makes six
  /// with the first a day old, not before; failures without an answer between them count for
  /// nothing. A 452 after the whole message, and a 421 at the greeting.
  @Test(arguments: [
    ("452 4.3.1 Insufficient system storage", true),
    ("421 4.3.2 Service not available, closing channel", false),
  ])
  func refusalsForNowReturnTheMessageAtTheBound(text: String, handedOver: Bool) async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let (syncerA, syncerB) = (try await rig.syncer(alice), try await rig.syncer(bob))
    let id = try await rig.queue(alice, "refused")
    try await rig.queue(bob, "fine")
    let start = rig.clock.now

    func refuse() async throws {
      serverA.scriptSubmissionNext(refusedForNow(text), handedOver: handedOver)
      try await syncerA.sendOutbox()
    }
    func offline() async throws {
      let entry = try await rig.entry(id, of: alice)
      rig.clock.advance(to: try #require(entry.retryAfter))
      serverA.scriptSubmissionNext(noAnswer(.timedOut), server: nil)
      try await syncerA.sendOutbox()
      #expect(try await rig.entry(id, of: alice).failureCount == entry.failureCount)
    }
    func next(at date: Date? = nil) async throws {
      let entry = try await rig.entry(id, of: alice)
      rig.clock.advance(to: max(try #require(entry.retryAfter), date ?? .distantPast))
    }

    for count in 1...5 {
      try await refuse()
      let entry = try await rig.entry(id, of: alice)
      #expect(entry.state == .waiting)
      #expect(entry.failureCount == count)
      #expect(entry.firstFailureAt == start)
      try await offline()
      try await next()
      if count == 1 { try await syncerB.sendOutbox() }
    }
    // The sixth, an hour on: six, but the first is not a day old.
    try await next(at: start.addingTimeInterval(3600))
    try await refuse()
    #expect(try await rig.entry(id, of: alice).failureCount == 6)
    // A day on, a failure without an answer still returns nothing.
    try await next(at: start.addingTimeInterval(24 * 3600))
    serverA.scriptSubmissionNext(noAnswer(.connectFailed), server: nil)
    try await syncerA.sendOutbox()
    #expect(try await rig.entry(id, of: alice).state == .waiting)
    try await next()
    try await refuse()

    #expect(try await rig.database.outbox(of: alice.id).isEmpty)
    let returned = try #require(try await rig.returned(alice, "refused"))
    #expect(returned.reason.reason == .temporary)
    #expect(returned.reason.message.contains(text))
    #expect(rig.outbox(alice).returned.map(\.subject) == ["refused"])
    #expect(serverA.acceptedSubmissions.isEmpty)
    #expect(subjects(serverB.acceptedSubmissions) == ["fine"])
  }

  /// Rule 3: a day and more of refusals for now returns nothing while fewer than six were
  /// counted.
  @Test func fewerThanSixRefusalsReturnNothingHoweverOld() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let syncerA = try await rig.syncer(alice)
    let id = try await rig.queue(alice, "slow")
    try await rig.queue(bob, "fine")
    try await rig.harness.syncOnce(bob)

    for count in 1...5 {
      serverA.scriptSubmissionNext(refusedForNow("450 4.2.0 Mailbox busy"))
      try await syncerA.sendOutbox()
      let entry = try await rig.entry(id, of: alice)
      #expect(entry.state == .waiting)
      #expect(entry.failureCount == count)
      rig.clock.advance(by: .seconds(24 * 3600))
    }
    #expect(try await rig.returned(alice, "slow") == nil)
    #expect(rig.outbox(alice).waiting.map(\.id) == [id])
    #expect(subjects(serverB.acceptedSubmissions) == ["fine"])
  }

  /// Rule 3: a server that takes two recipients and refuses the third counts as a refusal for
  /// now, and returns the message at the bound saying so (and its limit, when it said one).
  @Test(arguments: [nil, 2] as [Int?])
  func aRecipientLimitReturnsTheMessageAtTheBound(limit: Int?) async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let syncerA = try await rig.syncer(alice)
    let id = try await rig.queue(
      alice, "many", recipients: ["one@example.org", "two@example.org", "three@example.org"])
    try await rig.queue(bob, "few")
    try await rig.harness.syncOnce(bob)

    for attempt in 1...6 {
      serverA.scriptSubmissionNext(
        .notSent(
          OutgoingFailure(
            .recipientLimit(accepted: 2, limit: limit),
            serverText: "452 4.5.3 Too many recipients", detail: "too many recipients")))
      try await syncerA.sendOutbox()
      if attempt < 6 {
        #expect(try await rig.entry(id, of: alice).failureCount == attempt)
        rig.clock.advance(by: .seconds(5 * 3600))
      }
    }
    #expect(try await rig.database.outbox(of: alice.id).isEmpty)
    let returned = try #require(try await rig.returned(alice, "many"))
    #expect(returned.reason.reason == .recipientLimit)
    #expect(returned.reason.acceptedRecipients == 2)
    #expect(returned.reason.limit == limit.map(Int64.init))
    #expect(returned.reason.message.contains("accepted 2 recipients"))
    #expect(returned.reason.message.contains("at most 2") == (limit != nil))
    #expect(subjects(serverB.acceptedSubmissions) == ["few"])
  }

  /// Rule 4: a message in backoff, and one that may have been sent (awaiting the user), hold
  /// back no later message.
  @Test func aLaterMessageIsNotHeldBackByOneInBackoffOrAwaitingTheUser() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let syncerA = try await rig.syncer(alice)
    let start = rig.clock.now
    let backoff = try await rig.queue(alice, "backoff", at: start)
    let unknown = try await rig.queue(alice, "unknown", at: start.addingTimeInterval(1))
    try await rig.queue(alice, "third", at: start.addingTimeInterval(2))
    try await rig.queue(bob, "bob's")
    serverA.scriptSubmissionNext(refusedForNow("451 4.7.1 Try again later"))
    serverA.scriptSubmissionNext(lostAnswer)

    try await syncerA.sendOutbox()
    #expect(subjects(serverA.submissions) == ["backoff", "unknown", "third"])
    #expect(subjects(serverA.acceptedSubmissions) == ["third"])
    #expect(try await rig.entry(backoff, of: alice).state == .waiting)
    #expect(try await rig.entry(unknown, of: alice).state == .mayHaveBeenSent)

    // Before the first one's retry: a new message goes at once, the others stay.
    try await rig.queue(alice, "fourth")
    try await syncerA.sendOutbox()
    #expect(subjects(serverA.submissions) == ["backoff", "unknown", "third", "fourth"])
    #expect(rig.outbox(alice).waiting.map(\.id) == [backoff])
    #expect(rig.outbox(alice).mayHaveBeenSent.map(\.id) == [unknown])

    try await rig.harness.syncOnce(bob)
    #expect(subjects(serverB.acceptedSubmissions) == ["bob's"])
  }

  /// Rule 5: a failure that needs the user holds the whole account's outbox, at any time, until
  /// the user acts (updates the account, or syncs it by name); the other account sends.
  @Test(arguments: [
    OutgoingFailure.Reason.authenticationRejected, .credentialsMissing,
    .notOffered(.secureConnectionUpgrade), .notOffered(.signInMethod(offered: ["CRAM-MD5"])),
    .notConfigured,
  ])
  func aFailureThatNeedsTheUserHoldsTheWholeAccount(reason: OutgoingFailure.Reason)
    async throws
  {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let (syncerA, syncerB) = (try await rig.syncer(alice), try await rig.syncer(bob))
    let first = try await rig.queue(alice, "first")
    try await rig.queue(alice, "second", at: rig.clock.now.addingTimeInterval(1))
    try await rig.queue(bob, "bob's")
    serverA.scriptSubmissionNext(
      .notSent(OutgoingFailure(reason, detail: "the user must act")), server: nil)

    try await syncerA.sendOutbox()
    try await syncerB.sendOutbox()
    #expect(subjects(serverA.submissions) == ["first"])
    #expect(try await rig.database.sentSettings(of: alice.id).hold != nil)
    #expect(rig.outbox(alice).hold != nil)
    #expect(rig.outbox(alice).waiting.map(\.id) == [first])
    #expect(try await rig.database.drafts(of: alice.id).isEmpty)
    #expect(subjects(serverB.acceptedSubmissions) == ["bob's"])

    // A day later, a pass and another run send nothing.
    rig.clock.advance(by: .seconds(24 * 3600))
    try await rig.harness.syncOnce(alice)
    try await syncerA.sendOutbox()
    #expect(serverA.submissions.count == 1)

    await rig.harness.engine.update(alice)
    try await syncerA.sendOutbox()
    #expect(subjects(serverA.acceptedSubmissions) == ["first", "second"])
    #expect(try await rig.database.sentSettings(of: alice.id).hold == nil)
    #expect(rig.outbox(alice).hold == nil)
    #expect(rig.outbox(alice).entries.isEmpty)
  }

  /// Rule 5: a sync naming the account is the user acting too.
  @Test func aSyncNamingTheAccountReleasesTheHold() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let server = outboxServer()
    let alice = try await rig.account("alice", server)
    let syncer = try await rig.syncer(alice)
    try await rig.queue(alice, "held")
    server.scriptSubmissionNext(
      .notSent(OutgoingFailure(.authenticationRejected, detail: "535 bad password")), server: nil)
    try await syncer.sendOutbox()
    await rig.harness.engine.syncNow()
    try await syncer.sendOutbox()
    #expect(server.submissions.count == 1)

    await rig.harness.engine.syncNow(alice.id)
    try await syncer.sendOutbox()
    #expect(subjects(server.acceptedSubmissions) == ["held"])
  }

  /// Rule 6: a permanent refusal returns the message as a draft, with the reason (a refused
  /// recipient names the address); a file gone from the device too.
  @Test func aPermanentRefusalReturnsTheMessageAsADraftWithTheReason() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let syncerA = try await rig.syncer(alice)
    let start = rig.clock.now
    try await rig.queue(alice, "recipient", at: start)
    try await rig.queue(alice, "message", at: start.addingTimeInterval(1))
    try await rig.queue(alice, "large", at: start.addingTimeInterval(2))
    let missing = try await rig.queue(alice, "missing", at: start.addingTimeInterval(3))
    try await rig.queue(bob, "bob's")
    serverA.scriptSubmissionNext(
      .notSent(
        OutgoingFailure(
          .recipientRefused(address: "nobody@example.org", temporary: false),
          serverText: "550 5.1.1 No such user", detail: "the server refused a recipient")))
    serverA.scriptSubmissionNext(
      .notSent(
        OutgoingFailure(
          .refused(temporary: false), serverText: "554 5.7.1 Rejected as spam",
          detail: "the server refused the message")))
    serverA.scriptSubmissionNext(
      .notSent(
        OutgoingFailure(
          .tooLarge(limit: 1000), serverText: "552 5.3.4 Message too big",
          detail: "the message is too large")))
    let file = try #require(try await rig.database.outbox(of: alice.id).first { $0.id == missing })
    try FileManager.default.removeItem(at: rig.bodies.outgoingFileURL(file.file))

    try await syncerA.sendOutbox()
    try await rig.harness.syncOnce(bob)

    #expect(try await rig.database.outbox(of: alice.id).isEmpty)
    let recipient = try #require(try await rig.returned(alice, "recipient"))
    #expect(recipient.reason.reason == .recipientRefused)
    #expect(recipient.reason.address == "nobody@example.org")
    #expect(recipient.reason.message.contains("nobody@example.org"))
    #expect(try await rig.returned(alice, "message")?.reason.reason == .permanent)
    let large = try #require(try await rig.returned(alice, "large"))
    #expect(large.reason.reason == .tooLarge)
    #expect(large.reason.limit == 1000)
    #expect(try await rig.returned(alice, "missing")?.reason.reason == .fileMissing)
    #expect(serverA.submissions.count == 3)
    #expect(
      Set(rig.outbox(alice).returned.compactMap(\.subject))
        == ["recipient", "message", "large", "missing"])
    #expect(subjects(serverB.acceptedSubmissions) == ["bob's"])
  }

  /// Rule 7: an answer lost before the end of data was handed over proves nothing was sent: the
  /// message waits and goes again. One lost after it may have been sent: never sent again by
  /// itself, whatever passes and time, only when the user sends it again. A connection that
  /// failed after the end was marked, before it was written, the provider reports as not sent;
  /// the store takes only a refusal of the end as proof there, so it too waits for the user.
  @Test func aLostAnswerIsResentOnlyWhenNothingCanHaveBeenSent() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let syncerA = try await rig.syncer(alice)
    let start = rig.clock.now
    let before = try await rig.queue(alice, "before", at: start)
    let after = try await rig.queue(alice, "after", at: start.addingTimeInterval(1))
    let dropped = try await rig.queue(alice, "dropped", at: start.addingTimeInterval(2))
    try await rig.queue(bob, "bob's")
    serverA.scriptSubmissionNext(noAnswer(.connectionLost))
    serverA.scriptSubmissionNext(lostAnswer)
    serverA.scriptSubmissionNext(noAnswer(.connectionLost), handedOver: true)

    try await syncerA.sendOutbox()
    #expect(try await rig.entry(before, of: alice).state == .waiting)
    #expect(try await rig.entry(after, of: alice).state == .mayHaveBeenSent)
    #expect(try await rig.entry(after, of: alice).lastError?.reason == .answerLost)
    #expect(try await rig.entry(dropped, of: alice).state == .mayHaveBeenSent)

    for _ in 0..<3 {
      rig.clock.advance(by: .seconds(3600))
      try await rig.harness.syncOnce(alice)
    }
    await rig.harness.engine.syncNow(alice.id)
    try await syncerA.sendOutbox()
    #expect(subjects(serverA.submissions) == ["before", "after", "dropped", "before"])
    #expect(Set(rig.outbox(alice).mayHaveBeenSent.map(\.id)) == [after, dropped])

    try await rig.database.sendAgain(after)
    try await syncerA.sendOutbox()
    #expect(subjects(serverA.acceptedSubmissions) == ["before", "after"])
    #expect(rig.outbox(alice).mayHaveBeenSent.map(\.id) == [dropped])
    try await rig.harness.syncOnce(bob)
    #expect(subjects(serverB.acceptedSubmissions) == ["bob's"])
  }

  /// Where the process can die while sending: after each saved step of an attempt, and of the
  /// Sent copy's append.
  enum CrashPoint: CaseIterable, CustomTestStringConvertible {
    case attemptBegun, endOfDataMarked, answered, outcomeSaved, appendSaved, appendAnswered

    var testDescription: String { "\(self)" }
  }

  /// Rule 7: the process dies after each saved step (the syncer dropped, the store reopened, a
  /// new syncer): nothing is sent twice, nothing lost; what may have been sent waits for the
  /// user; the other account's message goes either way.
  @Test(arguments: CrashPoint.allCases)
  func aCrashAfterEachSavedStepSendsNothingTwiceAndLosesNothing(_ point: CrashPoint)
    async throws
  {
    let store = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MailSyncOutbox-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: store) }
    let database = store.appendingPathComponent("mail.sqlite")
    let folder = BodiesFolder()
    defer { folder.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let (idA, idB) = (AccountID(), AccountID())
    let entry: OutboxEntryID
    do {
      let first = try Outboxes(database: MailDatabase.open(at: database), folder: folder)
      let alice = try await first.account("alice", serverA, id: idA)
      let bob = try await first.account("bob", serverB, id: idB)
      entry = try await first.queue(alice, "once")
      try await first.queue(bob, "bob's")
      let syncer = try await first.syncer(alice)
      switch point {
      case .attemptBegun, .endOfDataMarked, .answered, .outcomeSaved:
        let step: AccountSyncer.OutboxStep =
          switch point {
          case .attemptBegun: .attemptBegun
          case .endOfDataMarked: .endOfDataMarked
          case .answered: .answered
          default: .outcomeSaved
          }
        await syncer.setOutboxHook { if $0 == step { throw SimulatedCrash() } }
      case .appendSaved, .appendAnswered:
        let step: AccountSyncer.OperationStep = point == .appendSaved ? .progressSaved : .answered
        await syncer.setOperationHook { if $0 == step { throw SimulatedCrash() } }
      }
      await #expect(throws: SimulatedCrash.self) { try await first.harness.syncOnce(alice) }
      try await first.harness.syncOnce(bob)
    }

    let second = try Outboxes(database: MailDatabase.open(at: database), folder: folder)
    let alice = try await second.harness.addAccount("alice", server: serverA, id: idA)
    let bob = try await second.harness.addAccount("bob", server: serverB, id: idB)
    try await second.harness.syncOnce(alice)
    try await second.harness.syncOnce(alice)
    try await second.harness.syncOnce(bob)

    let accepted = serverA.acceptedSubmissions.count
    let left = try await second.database.outbox(of: alice.id)
    switch point {
    case .attemptBegun, .outcomeSaved, .appendSaved, .appendAnswered:
      // Proven unsent, then sent once; or sent, with its copy appended once.
      #expect(accepted == 1)
      #expect(left.isEmpty)
      #expect(copies("once", in: "Sent", on: serverA) == 1)
      #expect(try await second.stored(alice, "Sent").count { $0.uid != nil } == 1)
    case .endOfDataMarked, .answered:
      // The end may have reached the server: the user decides.
      #expect(accepted == (point == .answered ? 1 : 0))
      #expect(left.map(\.id) == [entry])
      #expect(left.first?.state == .mayHaveBeenSent)
      #expect(second.outbox(alice).mayHaveBeenSent.map(\.id) == [entry])
      #expect(serverA.submissions.count == 1)
    }
    #expect(try await second.database.pendingOperations(of: alice.id).isEmpty)
    #expect(try await second.database.sentCopiesKeptOnDevice(of: alice.id).isEmpty)
    #expect(subjects(serverB.acceptedSubmissions) == ["bob's"])
    #expect(copies("bob's", in: "Sent", on: serverB) == 1)
  }

  /// Rule 8: a server that does not name the copy's UID: the next sync of Sent proves the copy
  /// by its Message-ID above the bound saved before the append; a lost answer to the append is
  /// proven the same way, never appended twice; an append that failed before the server did
  /// anything is appended again, once.
  @Test(arguments: ["not reported", "lost answer", "failed"])
  func aSentCopyWhoseUIDIsNotNamedIsProvenByItsMessageID(_ case: String) async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    try await rig.queue(alice, "copy")
    try await rig.queue(bob, "bob's")
    switch `case` {
    case "not reported": serverA.setReportsNewUIDs(false)
    case "lost answer": serverA.loseAnswerNext(.appendMessage)
    default:
      serverA.failNext(
        .appendMessage, with: MailProviderError(.transient, "connection lost", sessionEnded: true))
    }

    try await rig.harness.syncOnce(alice)
    try await rig.harness.syncOnce(bob)
    if `case` != "not reported" {
      rig.clock.advance(by: .seconds(60))
      try await rig.harness.syncOnce(alice)
    }

    #expect(copies("copy", in: "Sent", on: serverA) == 1)
    #expect(appends(serverA) == (`case` == "failed" ? 2 : 1))
    let sent = try await rig.stored(alice, "Sent")
    #expect(sent.filter { $0.header.messageIDHeader == Outboxes.messageID("copy") }.count == 1)
    #expect(sent.allSatisfy { $0.uid != nil })
    #expect(try await rig.database.pendingOperations(of: alice.id).isEmpty)
    #expect(try await rig.database.sentCopiesKeptOnDevice(of: alice.id).isEmpty)
    #expect(copies("bob's", in: "Sent", on: serverB) == 1)
  }

  /// Rule 8: the answer to an append is lost, then Sent is rebuilt (a new UIDVALIDITY) before
  /// its sync: the copy is still found by its Message-ID, never appended again.
  @Test func aLostAppendAnswerThenARebuiltSentAppendsOnce() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    serverA.appendMessages(3, to: "Sent")
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    try await rig.queue(alice, "rebuilt")
    try await rig.queue(bob, "bob's")
    let syncer = try await rig.syncer(alice)
    serverA.loseAnswerNext(.appendMessage)
    try await syncer.sendOutbox()
    try? await syncer.sendPendingOperations()
    #expect(appends(serverA) == 1)
    serverA.resetValidity(of: "Sent")

    for _ in 0..<3 {
      rig.clock.advance(by: .seconds(60))
      try await rig.harness.syncOnce(alice)
    }
    try await rig.harness.syncOnce(bob)

    #expect(copies("rebuilt", in: "Sent", on: serverA) == 1)
    #expect(appends(serverA) == 1)
    let sent = try await rig.stored(alice, "Sent")
    #expect(sent.filter { $0.header.messageIDHeader == Outboxes.messageID("rebuilt") }.count == 1)
    #expect(try await rig.database.pendingOperations(of: alice.id).isEmpty)
    #expect(try await rig.database.sentCopiesKeptOnDevice(of: alice.id).isEmpty)
    #expect(copies("bob's", in: "Sent", on: serverB) == 1)
  }

  /// Rule 8: a provider that files its copy itself: no append; a targeted sync of Sent between
  /// passes shows the copy at once. Copies turned off: neither.
  @Test func aProviderFilingItsOwnCopyGetsNoAppendAndSentIsSynced() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    serverA.setFilesSentMessagesItself(true)
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    try await rig.database.setSentCopyMode(SentCopyMode.none, for: bob.id)
    try await rig.queue(alice, "filed")
    try await rig.queue(bob, "uncopied")
    serverA.performDuring(.submit) {
      var header = FakeMailServer.sampleHeader(50)
      header.messageIDHeader = Outboxes.messageID("filed")
      serverA.append(header, to: "Sent")
    }

    try await rig.syncer(alice).sendOutbox(syncingSent: true)
    try await rig.syncer(bob).sendOutbox(syncingSent: true)

    #expect(subjects(serverA.acceptedSubmissions) == ["filed"])
    #expect(appends(serverA) == 0)
    let sent = try await rig.stored(alice, "Sent")
    #expect(sent.contains { $0.header.messageIDHeader == Outboxes.messageID("filed") })
    #expect(try await rig.database.pendingOperations(of: alice.id).isEmpty)

    try await rig.harness.syncOnce(bob)
    #expect(subjects(serverB.acceptedSubmissions) == ["uncopied"])
    #expect(appends(serverB) == 0)
    #expect(try await rig.stored(bob, "Sent").isEmpty)
    #expect(try await rig.database.outbox(of: bob.id).isEmpty)
  }

  /// Rule 8: an account without a Sent mailbox still sends; the copy waits, shown, with no
  /// error and no attempts while there is none; once the server has one, the copy is appended.
  @Test func withoutASentMailboxTheMessageIsSentAndItsCopyWaits() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let serverA = outboxServer(mailboxes: [
      FakeMailServer.mailbox("INBOX", role: .inbox), FakeMailServer.mailbox("Archive"),
    ])
    let serverB = outboxServer()
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let entry = try await rig.queue(alice, "nowhere")
    try await rig.queue(bob, "bob's")

    for _ in 0..<3 {
      try await rig.harness.syncOnce(alice)
      rig.clock.advance(by: .seconds(600))
    }
    try await rig.harness.syncOnce(bob)
    #expect(subjects(serverA.acceptedSubmissions) == ["nowhere"])
    #expect(try await rig.entry(entry, of: alice).state == .sentCopyWaiting)
    #expect(rig.outbox(alice).copiesWaitingForSentMailbox.map(\.id) == [entry])
    #expect(appends(serverA) == 0)
    #expect(rig.outbox(alice).entries.allSatisfy { $0.lastError == nil })

    serverA.addMailbox(FakeMailServer.mailbox("Sent", role: .sent))
    try await rig.harness.syncOnce(alice)
    try await rig.harness.syncOnce(alice)
    #expect(copies("nowhere", in: "Sent", on: serverA) == 1)
    #expect(try await rig.database.outbox(of: alice.id).isEmpty)
    #expect(rig.outbox(alice).entries.isEmpty)
    #expect(copies("bob's", in: "Sent", on: serverB) == 1)
  }

  /// Rule 8: a copy the server refuses for good is kept on this device, marked, and reported.
  @Test func aSentCopyRefusedForGoodIsKeptAndReported() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    try await rig.queue(alice, "refused copy")
    try await rig.queue(bob, "bob's")
    serverA.failNext(
      .appendMessage,
      with: MailProviderError(.permanent, "NO [OVERQUOTA] Quota exceeded", sessionEnded: false))

    try await rig.harness.syncOnce(alice)
    try await rig.harness.syncOnce(alice)
    try await rig.harness.syncOnce(bob)

    #expect(subjects(serverA.acceptedSubmissions) == ["refused copy"])
    #expect(copies("refused copy", in: "Sent", on: serverA) == 0)
    #expect(appends(serverA) == 1)
    let kept = try await rig.database.sentCopiesKeptOnDevice(of: alice.id)
    #expect(kept.map(\.subject) == ["refused copy"])
    #expect(kept.first?.reason == .refused)
    #expect(kept.first?.serverAnswer?.contains("Quota exceeded") == true)
    #expect(rig.outbox(alice).keptSentCopies.map(\.subject) == ["refused copy"])
    #expect(try await rig.database.pendingOperations(of: alice.id).isEmpty)
    #expect(copies("bob's", in: "Sent", on: serverB) == 1)
  }

  /// Rule 8: a Sent mailbox the server says is gone before the copy is appended: the message
  /// stays sent, the copy is kept on this device and reported, and nothing loops.
  @Test func aSentMailboxGoneBeforeTheAppendKeepsTheCopy() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    try await rig.queue(alice, "orphan")
    try await rig.queue(bob, "bob's")
    try await rig.syncer(alice).sendOutbox()
    serverA.deleteMailbox("Sent")

    for _ in 0..<3 {
      try await rig.harness.syncOnce(alice)
      rig.clock.advance(by: .seconds(600))
    }
    try await rig.harness.syncOnce(bob)

    #expect(subjects(serverA.acceptedSubmissions) == ["orphan"])
    #expect(appends(serverA) == 0)
    let kept = try await rig.database.sentCopiesKeptOnDevice(of: alice.id)
    #expect(kept.map(\.subject) == ["orphan"])
    #expect(kept.first?.reason == .sentMailboxGone)
    #expect(rig.outbox(alice).keptSentCopies.count == 1)
    #expect(try await rig.database.pendingOperations(of: alice.id).isEmpty)
    #expect(try await rig.database.outbox(of: alice.id).isEmpty)
    #expect(copies("bob's", in: "Sent", on: serverB) == 1)
  }

  /// Rule 9: the size limit the outgoing server announced is saved per account; a reply marks
  /// its original answered.
  @Test func theAnnouncedSizeLimitIsSavedAndAReplyMarksItsOriginal() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    serverA.setOutgoingInfo(
      OutgoingServerInfo(
        sizeLimit: 12_345, acceptsNonASCIIAddresses: false, accepts8BitContent: true))
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let original = try #require(try await rig.stored(alice, "INBOX").first)
    try await rig.queue(alice, "reply", kind: .reply, original: original.id)
    try await rig.queue(bob, "bob's")

    try await rig.harness.syncOnce(alice)
    try await rig.harness.syncOnce(bob)

    #expect(try await rig.database.sentSettings(of: alice.id).outgoingSizeLimit == 12_345)
    #expect(
      try await rig.database.sentSettings(of: bob.id).outgoingSizeLimit
        == Int64(FakeMailServer.defaultOutgoingInfo.sizeLimit ?? 0))
    let uid = try #require(original.uid)
    #expect(serverA.header(uid: uid, in: "INBOX")?.flags.contains(.answered) == true)
  }

  // MARK: The last look

  /// The last look of an engine that stops after one pass sends a message another process
  /// queued since the last run, once, with its Sent copy; never one the last run failed on and
  /// that waits for its retry time, even when that time has come. Once only.
  @Test func theLastLookSendsWhatWasQueuedSinceAndNotWhatTheLastRunFailedOn() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let (syncerA, syncerB) = (try await rig.syncer(alice), try await rig.syncer(bob))
    let start = rig.clock.now
    let offline = try await rig.queue(alice, "offline", at: start)
    let later = try await rig.queue(alice, "later", at: start.addingTimeInterval(1))
    serverA.scriptSubmissionNext(noAnswer(.connectionLost), server: nil)
    serverA.scriptSubmissionNext(refusedForNow("451 4.7.1 Try again later"))
    try await syncerA.sendOutbox()
    let failed = [
      try await rig.entry(offline, of: alice), try await rig.entry(later, of: alice),
    ]
    #expect(failed.map(\.state) == [.waiting, .waiting])
    // Their retry time has come; nothing was queued since: nothing is sent.
    rig.clock.advance(to: try #require(failed.compactMap(\.retryAfter).max()))
    await syncerA.sendWhatWasRecordedSinceLastRun()
    await syncerB.sendWhatWasRecordedSinceLastRun()
    #expect(serverA.submissions.count == 2)
    #expect(serverB.submissions.isEmpty)

    // Another process queues one for each account: each goes, alone, with its Sent copy.
    try await rig.queue(alice, "new")
    try await rig.queue(bob, "bob's")
    await syncerA.sendWhatWasRecordedSinceLastRun()
    await syncerB.sendWhatWasRecordedSinceLastRun()
    #expect(subjects(serverA.submissions) == ["offline", "later", "new"])
    #expect(subjects(serverA.acceptedSubmissions) == ["new"])
    #expect(subjects(serverB.acceptedSubmissions) == ["bob's"])
    #expect(copies("new", in: "Sent", on: serverA) == 1)
    #expect(copies("bob's", in: "Sent", on: serverB) == 1)
    #expect(try await rig.database.pendingOperations(of: alice.id).isEmpty)
    let left = try await rig.database.outbox(of: alice.id)
    #expect(left.map(\.id) == [offline, later])
    #expect(left.map(\.state) == [.waiting, .waiting])
    #expect(left.map(\.attemptCount) == [1, 1])
    #expect(try await rig.database.outbox(of: bob.id).isEmpty)

    // Once only: a look with nothing new sends nothing.
    await syncerA.sendWhatWasRecordedSinceLastRun()
    #expect(serverA.submissions.count == 3)
  }

  /// The last look leaves a message that may have been sent, and attempts left in flight (a
  /// process that died while sending), as they are: it neither sends them nor settles them;
  /// a message queued since goes.
  @Test func theLastLookLeavesWhatMayHaveBeenSentOrIsInFlight() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let server = outboxServer()
    let alice = try await rig.account("alice", server)
    let syncer = try await rig.syncer(alice)
    let start = rig.clock.now
    let maybe = try await rig.queue(alice, "maybe", at: start)
    server.scriptSubmissionNext(lostAnswer)
    try await syncer.sendOutbox()
    #expect(try await rig.entry(maybe, of: alice).state == .mayHaveBeenSent)
    let begun = try await rig.queue(alice, "begun", at: start.addingTimeInterval(1))
    try await rig.database.beginAttempt(begun, at: start)
    let marked = try await rig.queue(alice, "marked", at: start.addingTimeInterval(2))
    try await rig.database.beginAttempt(marked, at: start)
    try await rig.database.markEndOfData(marked)
    rig.clock.advance(by: .seconds(24 * 3600))

    await syncer.sendWhatWasRecordedSinceLastRun()
    #expect(server.submissions.count == 1)

    try await rig.queue(alice, "new", at: start.addingTimeInterval(3))
    await syncer.sendWhatWasRecordedSinceLastRun()
    #expect(subjects(server.submissions) == ["maybe", "new"])
    #expect(subjects(server.acceptedSubmissions) == ["new"])
    let left = try await rig.database.outbox(of: alice.id)
    #expect(left.map(\.id) == [maybe, begun, marked])
    #expect(left.map(\.state) == [.mayHaveBeenSent, .sending, .awaitingAnswer])
  }

  /// The last look signs in to no account held for the user: neither one whose sending is held
  /// (a rejected password at the outgoing server), nor one whose sync is (at the incoming
  /// server). A message queued since stays queued.
  @Test(arguments: [true, false])
  func theLastLookSignsInToNoAccountHeldForTheUser(sendingHeld: Bool) async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let server = outboxServer()
    let alice = try await rig.account("alice", server)
    let syncer = try await rig.syncer(alice)
    if sendingHeld {
      try await rig.queue(alice, "held")
      server.scriptSubmissionNext(
        .notSent(OutgoingFailure(.authenticationRejected, detail: "535 bad password")),
        server: nil)
      try await syncer.sendOutbox()
      #expect(try await rig.database.sentSettings(of: alice.id).hold != nil)
    } else {
      let issue = SyncIssue(kind: .authenticationRejected, detail: "bad password")
      #expect(await syncer.hold(issue, namedSince: await syncer.namedRequests))
    }
    let submissions = server.submissions.count
    let sessions = server.calls.filter { $0 == .openSession }.count

    let new = try await rig.queue(alice, "new")
    await syncer.sendWhatWasRecordedSinceLastRun()

    #expect(server.submissions.count == submissions)
    #expect(server.calls.filter { $0 == .openSession }.count == sessions)
    #expect(try await rig.entry(new, of: alice).state == .queued)
  }
}

// MARK: - Evidence of a Sent copy

/// Files a message with `subject`'s Message-ID in the mailbox at `path` of `server`, as a
/// provider that files sent mail itself does.
private func fileCopy(_ subject: String, in path: String = "Sent", on server: FakeMailServer) {
  var header = FakeMailServer.sampleHeader(90)
  header.messageIDHeader = Outboxes.messageID(subject)
  header.subject = subject
  server.append(header, to: path)
}

/// Whether a call changes something on a server or sends: a submission, an append, a change of
/// flags, a move, a copy or a removal.
private func changesSomething(_ call: FakeMailServer.Call) -> Bool {
  switch call {
  case .submit, .appendMessage, .changeFlags, .moveMessages, .copyMessages, .removeMessages:
    true
  default: false
  }
}

/// `entry` without the evidence of its Sent copy: what a look must leave as it was.
private func withoutEvidence(_ entry: OutboxEntry) -> OutboxEntry {
  var entry = entry
  entry.sentCopyEvidence = nil
  return entry
}

/// Rule 7 (0026): where the provider files sent mail itself, a copy with the Message-ID of a
/// message that may have been sent, found in Sent, is shown as evidence and never acted on.
@Suite(.timeLimit(.minutes(1)))
struct SentCopyEvidenceTests {
  /// (a) The copy is in Sent when the pass after the lost answer syncs it: found, with the
  /// stored copy; the entry is otherwise exactly as it was, still in the outbox and waiting for
  /// the user: nothing is submitted, appended, changed or removed, no action is queued.
  @Test func aCopyInSentIsFoundAndNothingElseChanges() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let server = outboxServer()
    server.setFilesSentMessagesItself(true)
    let alice = try await rig.account("alice", server)
    let entry = try await rig.queue(alice, "filed")
    server.scriptSubmissionNext(lostAnswer)
    server.performDuring(.submit) { fileCopy("filed", on: server) }
    try await rig.syncer(alice).sendOutbox()
    let before = try await rig.entry(entry, of: alice)
    #expect(before.state == .mayHaveBeenSent && before.sentCopyEvidence == nil)
    let calls = server.calls.count

    try await rig.harness.syncOnce(alice)

    let after = try await rig.entry(entry, of: alice)
    let copy = try #require(
      try await rig.stored(alice, "Sent").first {
        $0.header.messageIDHeader == Outboxes.messageID("filed")
      })
    #expect(after.sentCopyEvidence == .found(foundAt: rig.clock.now, message: copy.id))
    #expect(withoutEvidence(after) == before)
    #expect(!server.calls.dropFirst(calls).contains(where: changesSomething))
    #expect(server.submissions.count == 1)
    #expect(copies("filed", in: "Sent", on: server) == 1)
    #expect(try await rig.database.pendingOperations(of: alice.id).isEmpty)
    #expect(rig.outbox(alice).mayHaveBeenSent.map(\.id) == [entry])
    #expect(rig.outbox(alice).entries.first?.sentCopyEvidence == after.sentCopyEvidence)

    // Later passes leave it found and the message waiting for the user.
    rig.clock.advance(by: .seconds(3600))
    try await rig.harness.syncOnce(alice)
    #expect(try await rig.entry(entry, of: alice) == after)
    #expect(server.submissions.count == 1)
  }

  /// (b) No copy when the message may have been sent: not found, with the time of the sync of
  /// Sent that looked (a targeted one at once between passes); looked again at each later pass
  /// while none is there; found once the provider filed it late. Nothing else changes.
  @Test func noCopyIsNotFoundAndALaterPassFindsOneFiledLate() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let server = outboxServer()
    server.setFilesSentMessagesItself(true)
    let alice = try await rig.account("alice", server)
    let entry = try await rig.queue(alice, "late")
    server.scriptSubmissionNext(lostAnswer)
    let first = rig.clock.now

    try await rig.syncer(alice).sendOutbox(syncingSent: true)
    let before = try await rig.entry(entry, of: alice)
    #expect(before.state == .mayHaveBeenSent)
    #expect(before.sentCopyEvidence == .notFound(checkedAt: first))

    rig.clock.advance(by: .seconds(300))
    try await rig.harness.syncOnce(alice)
    let second = try await rig.entry(entry, of: alice)
    #expect(second.sentCopyEvidence == .notFound(checkedAt: rig.clock.now))
    #expect(withoutEvidence(second) == withoutEvidence(before))

    fileCopy("late", on: server)
    rig.clock.advance(by: .seconds(300))
    let calls = server.calls.count
    try await rig.harness.syncOnce(alice)
    let after = try await rig.entry(entry, of: alice)
    let copy = try #require(
      try await rig.stored(alice, "Sent").first {
        $0.header.messageIDHeader == Outboxes.messageID("late")
      })
    #expect(after.sentCopyEvidence == .found(foundAt: rig.clock.now, message: copy.id))
    #expect(withoutEvidence(after) == withoutEvidence(before))
    #expect(!server.calls.dropFirst(calls).contains(where: changesSomething))
    #expect(server.submissions.count == 1)

    // Sending it again forgets the evidence with the rest of the attempt.
    try await rig.database.sendAgain(entry)
    #expect(try await rig.entry(entry, of: alice).sentCopyEvidence == nil)
  }

  /// (c) A provider that does not file sent mail itself (a generic account): no look at all,
  /// even with a copy in Sent, and no sync of Sent for it between passes.
  @Test func anAccountWhoseProviderFilesNothingIsNeverLookedFor() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let server = outboxServer()
    let alice = try await rig.account("alice", server)
    let entry = try await rig.queue(alice, "generic")
    server.scriptSubmissionNext(lostAnswer)
    server.performDuring(.submit) { fileCopy("generic", on: server) }
    let calls = server.calls.count

    try await rig.syncer(alice).sendOutbox(syncingSent: true)
    #expect(
      server.calls.dropFirst(calls).allSatisfy { if case .submit = $0 { true } else { false } })
    try await rig.harness.syncOnce(alice)
    rig.clock.advance(by: .seconds(300))
    try await rig.harness.syncOnce(alice)

    // The copy is stored, yet nothing was recorded: no look was made.
    #expect(
      try await rig.stored(alice, "Sent").contains {
        $0.header.messageIDHeader == Outboxes.messageID("generic")
      })
    let after = try await rig.entry(entry, of: alice)
    #expect(after.state == .mayHaveBeenSent)
    #expect(after.sentCopyEvidence == nil)
  }

  /// (d) A look that cannot be made records nothing: offline (no session), or no Sent mailbox
  /// known. Not known stays not known, never "not found"; a "not found" from before keeps its
  /// time; the state never changes.
  @Test func aLookThatCannotBeMadeRecordsNothing() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let server = outboxServer()
    server.setFilesSentMessagesItself(true)
    let noSent = outboxServer(mailboxes: [
      FakeMailServer.mailbox("INBOX", role: .inbox), FakeMailServer.mailbox("Archive"),
    ])
    noSent.setFilesSentMessagesItself(true)
    let alice = try await rig.account("alice", server)
    let bob = try await rig.account("bob", noSent)
    let entry = try await rig.queue(alice, "offline")
    let bobs = try await rig.queue(bob, "nowhere")
    server.scriptSubmissionNext(lostAnswer)
    noSent.scriptSubmissionNext(lostAnswer)
    let offline = MailProviderError(.transient, "the network is down", sessionEnded: true)

    server.failNext(.openSession, with: offline)
    await #expect(throws: (any Error).self) { try await rig.harness.syncOnce(alice) }
    let before = try await rig.entry(entry, of: alice)
    #expect(before.state == .mayHaveBeenSent && before.sentCopyEvidence == nil)

    try await rig.harness.syncOnce(bob)
    try await rig.harness.syncOnce(bob)
    let nowhere = try await rig.entry(bobs, of: bob)
    #expect(nowhere.state == .mayHaveBeenSent && nowhere.sentCopyEvidence == nil)

    // Looked once; then offline again, with the copy filed meanwhile: as it was.
    let looked = rig.clock.now
    try await rig.harness.syncOnce(alice)
    #expect(
      try await rig.entry(entry, of: alice).sentCopyEvidence == .notFound(checkedAt: looked))
    fileCopy("offline", on: server)
    rig.clock.advance(by: .seconds(300))
    server.failNext(.openSession, with: offline)
    await #expect(throws: (any Error).self) { try await rig.harness.syncOnce(alice) }
    let after = try await rig.entry(entry, of: alice)
    #expect(after.sentCopyEvidence == .notFound(checkedAt: looked))
    #expect(withoutEvidence(after) == before)
    #expect(server.submissions.count == 1 && noSent.submissions.count == 1)
  }

  /// (e) Two accounts whose Sent mailboxes may hold the same Message-ID string: each looks in
  /// its own Sent only. Bob's copy is found for bob, never for alice, whose Sent has none.
  @Test func eachAccountLooksInItsOwnSentOnly() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let (serverA, serverB) = (outboxServer(), outboxServer())
    serverA.setFilesSentMessagesItself(true)
    serverB.setFilesSentMessagesItself(true)
    let alice = try await rig.account("alice", serverA)
    let bob = try await rig.account("bob", serverB)
    let alices = try await rig.queue(alice, "same")
    let bobs = try await rig.queue(bob, "same")
    serverA.scriptSubmissionNext(lostAnswer)
    serverB.scriptSubmissionNext(lostAnswer)
    serverB.performDuring(.submit) { fileCopy("same", on: serverB) }

    try await rig.harness.syncOnce(bob)
    try await rig.harness.syncOnce(alice)

    let now = rig.clock.now
    #expect(try await rig.entry(alices, of: alice).sentCopyEvidence == .notFound(checkedAt: now))
    guard case .found = try await rig.entry(bobs, of: bob).sentCopyEvidence else {
      Issue.record("bob's copy is not found")
      return
    }
    // The store never looks in another account's mailbox.
    let bobsSent = try #require(
      try await rig.database.mailboxes(of: bob.id).first { $0.mailbox.path == "Sent" }
    ).id
    await #expect(throws: MailStoreError.self) {
      try await rig.database.recordSentCopyLook(of: alice.id, in: bobsSent, syncStartedAt: now)
    }
    #expect(try await rig.entry(alices, of: alice).sentCopyEvidence == .notFound(checkedAt: now))
  }

  /// (f) A sync of Sent that began before the message may have been sent proves nothing about
  /// it: that sync records no "not found" (the entry stays not looked for); the next one does.
  @Test func aSyncOfSentThatBeganBeforeTheMessageMayHaveBeenSentRecordsNothing() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let server = outboxServer()
    server.setFilesSentMessagesItself(true)
    let alice = try await rig.account("alice", server)
    let entry = try await rig.queue(alice, "meanwhile")
    let sent = try #require(
      try await rig.database.mailboxes(of: alice.id).first { $0.mailbox.path == "Sent" }
    ).id
    let began = rig.clock.now
    rig.clock.advance(by: .seconds(60))
    server.scriptSubmissionNext(lostAnswer)
    try await rig.syncer(alice).sendOutbox()
    let before = try await rig.entry(entry, of: alice)
    #expect(before.state == .mayHaveBeenSent && before.sentCopyEvidence == nil)

    // The sync of Sent that began before the lost answer ends after it.
    let changed = try await rig.database.recordSentCopyLook(
      of: alice.id, in: sent, syncStartedAt: began)
    #expect(changed.isEmpty)
    #expect(try await rig.entry(entry, of: alice) == before)

    rig.clock.advance(by: .seconds(300))
    try await rig.harness.syncOnce(alice)
    let after = try await rig.entry(entry, of: alice)
    #expect(after.sentCopyEvidence == .notFound(checkedAt: rig.clock.now))
    #expect(withoutEvidence(after) == before)
  }

  /// (g) A copy in Sent whose header is too large to fetch is stored without its Message-ID: it
  /// may be the copy of any message that may have been sent since a day before it arrived, so
  /// the look records nothing for those (not known, never "not found"; an earlier "not found"
  /// keeps its time). Such a message from long before does not count.
  @Test func aCopyStoredWithoutItsMessageIDLeavesItNotKnown() async throws {
    let rig = try Outboxes()
    defer { rig.remove() }
    let server = outboxServer()
    server.setFilesSentMessagesItself(true)
    let alice = try await rig.account("alice", server)
    var old = FakeMailServer.sampleHeader(91)
    old.receivedDate = rig.clock.now.addingTimeInterval(-2 * 86_400)
    server.makeHeaderTooLarge(uid: server.append(old, to: "Sent"), in: "Sent")
    let first = try await rig.queue(alice, "first")
    server.scriptSubmissionNext(lostAnswer)
    try await rig.syncer(alice).sendOutbox()
    try await rig.harness.syncOnce(alice)
    let looked = rig.clock.now
    #expect(try await rig.stored(alice, "Sent").map(\.header.messageIDHeader) == [nil])
    #expect(
      try await rig.entry(first, of: alice).sentCopyEvidence == .notFound(checkedAt: looked))

    rig.clock.advance(by: .seconds(300))
    let second = try await rig.queue(alice, "second")
    var copy = FakeMailServer.sampleHeader(92)
    copy.messageIDHeader = Outboxes.messageID("second")
    copy.receivedDate = rig.clock.now
    server.scriptSubmissionNext(lostAnswer)
    server.performDuring(.submit) { [copy] in
      server.makeHeaderTooLarge(uid: server.append(copy, to: "Sent"), in: "Sent")
    }
    try await rig.syncer(alice).sendOutbox()
    let before = try await rig.entry(second, of: alice)
    rig.clock.advance(by: .seconds(300))
    try await rig.harness.syncOnce(alice)

    #expect(try await rig.stored(alice, "Sent").map(\.header.messageIDHeader) == [nil, nil])
    #expect(try await rig.entry(second, of: alice) == before)
    #expect(try await rig.entry(second, of: alice).sentCopyEvidence == nil)
    #expect(
      try await rig.entry(first, of: alice).sentCopyEvidence == .notFound(checkedAt: looked))
    #expect(server.submissions.count == 2)
  }
}
