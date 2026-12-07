import Foundation
import GRDB
import MailModel
import Testing

@testable import MailStore

@Suite struct OutboxTests {
  private let start = SendingWorld.start

  private func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

  /// A message goes through the saved steps of an attempt to being sent, each transition
  /// allowed only from its states; a refused transition throws and changes nothing.
  @Test func stepsFollowTheAllowedTransitions() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let id = try await world.queue(world.first, "Steps")
    let other = try await world.entry(in: .queued, of: world.second, "Other account")
    var entry = try #require(await store.outboxEntry(id))
    #expect(entry.state == .queued && entry.attemptCount == 0 && entry.queuedAt == start)
    #expect(entry.message.subject == "Steps" && entry.message.recipients == ["friend@example.org"])

    // The end of data cannot be marked before an attempt began.
    let before = try await world.snapshot()
    await #expect(throws: OutgoingMailError.transitionNotAllowed(id, from: .queued, .markEndOfData))
    {
      try await store.markEndOfData(id)
    }
    await #expect(throws: OutgoingMailError.transitionNotAllowed(id, from: .queued, .recordSent)) {
      try await store.recordSent(id, at: start, copy: .none)
    }
    #expect(try await world.snapshot() == before)

    try await store.beginAttempt(id, at: at(1))
    entry = try #require(await store.outboxEntry(id))
    #expect(entry.state == .sending && entry.attemptCount == 1 && entry.attemptStartedAt == at(1))
    // An attempt in flight is not discarded: its end of data may be about to go out.
    await #expect(throws: OutgoingMailError.transitionNotAllowed(id, from: .sending, .discard)) {
      try await store.discardOutboxEntry(id)
    }

    try await store.markEndOfData(id)
    #expect(try await store.outboxEntry(id)?.state == .awaitingAnswer)
    await #expect(
      throws: OutgoingMailError.transitionNotAllowed(id, from: .awaitingAnswer, .sendAgain)
    ) {
      try await store.sendAgain(id)
    }

    try await store.markMayHaveBeenSent(id, at: at(2))
    entry = try #require(await store.outboxEntry(id))
    #expect(entry.state == .mayHaveBeenSent && entry.lastError?.reason == .answerLost)
    // Never tried again by itself.
    #expect(try await store.dueOutboxEntries(of: world.first.id, at: at(1_000)).isEmpty)
    await #expect(
      throws: OutgoingMailError.transitionNotAllowed(id, from: .mayHaveBeenSent, .beginAttempt)
    ) {
      try await store.beginAttempt(id, at: at(3))
    }

    // The user marks it as sent: its Sent copy waits for a mailbox, then is filed.
    try await store.recordSent(id, at: at(4), copy: .waitForMailbox)
    entry = try #require(await store.outboxEntry(id))
    #expect(entry.state == .sentCopyWaiting && entry.sentAt == at(4) && !entry.state.isUnsent)
    let sent = try world.sent(world.first)
    let copy = try #require(await store.fileSentCopy(id, as: .append(to: sent)))
    #expect(try await store.outboxEntry(id) == nil)
    let message = try #require(await store.message(copy))
    #expect(message.mailboxID == sent && message.uid == nil)
    #expect(message.header.receivedDate == at(4) && message.header.flags.contains(.seen))

    // A transition of an entry that left the outbox.
    await #expect(throws: OutgoingMailError.outboxEntryNotFound(id)) {
      try await store.beginAttempt(id, at: at(5))
    }
    // The other account's entry did not move.
    #expect(try await store.outboxEntry(other)?.state == .queued)
    #expect(try await store.outbox(of: world.second.id).map(\.id) == [other])
  }

  /// A crash during an attempt is settled from the saved step: before the end of data, the
  /// message was not sent and is due again; after it, it may have been sent.
  @Test func interruptedAttemptsAreSettledFromTheirSavedStep() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let beforeEnd = try await world.entry(in: .sending, of: world.first, "Before")
    let failedBefore = try await world.queue(world.first, "Failed before")
    try await store.beginAttempt(failedBefore, at: start)
    try await store.recordSendFailure(failedBefore, SendingWorld.temporary, at: start)
    try await store.beginAttempt(failedBefore, at: at(10))
    let afterEnd = try await world.entry(in: .awaitingAnswer, of: world.first, "After")
    let otherAccount = try await world.entry(in: .awaitingAnswer, of: world.second, "Other")

    let settled = try await store.settleInterruptedSends(of: world.first.id, at: at(20))
    #expect(settled == [beforeEnd, failedBefore, afterEnd])
    #expect(try await store.outboxEntry(beforeEnd)?.state == .queued)
    let failed = try #require(await store.outboxEntry(failedBefore))
    #expect(failed.state == .waiting && failed.retryAfter == nil && failed.failureCount == 1)
    let after = try #require(await store.outboxEntry(afterEnd))
    #expect(after.state == .mayHaveBeenSent && after.lastError?.reason == .answerLost)
    #expect(after.lastErrorAt == at(20))
    #expect(try await store.outboxEntry(otherAccount)?.state == .awaitingAnswer)
    #expect(
      try await store.dueOutboxEntries(of: world.first.id, at: at(20)).map(\.id)
        == [beforeEnd, failedBefore])
  }

  /// Each account's outbox is sent oldest first; an entry waiting for its retry time does not
  /// keep later ones from being due; a rejected password holds only its own account.
  @Test func outboxIsOldestFirstAndLaterEntriesAreDueWhileAnEarlierOneWaits() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let one = try await world.queue(world.first, "One")
    let elsewhere = try await world.queue(world.second, "Elsewhere")
    let two = try await world.queue(world.first, "Two")
    let three = try await world.queue(world.first, "Three")
    #expect(try await store.outbox(of: world.first.id).map(\.id) == [one, two, three])
    #expect(try await store.outbox(of: world.second.id).map(\.id) == [elsewhere])

    try await store.beginAttempt(one, at: start)
    try await store.recordSendFailure(one, SendingWorld.temporary, at: start, retryAfter: at(600))
    #expect(
      try await store.dueOutboxEntries(of: world.first.id, at: at(1)).map(\.id) == [two, three])
    #expect(
      try await store.dueOutboxEntries(of: world.first.id, at: at(600)).map(\.id)
        == [one, two, three])
    // The user sends it again: due at once, its failure kept.
    try await store.sendAgain(one)
    let again = try #require(await store.outboxEntry(one))
    #expect(again.state == .waiting && again.retryAfter == nil && again.failureCount == 1)
    #expect(
      try await store.dueOutboxEntries(of: world.first.id, at: at(1)).map(\.id) == [
        one, two, three,
      ])

    // A rejected password holds the first account's sending, not the second's.
    try await store.beginAttempt(two, at: at(2))
    let rejected = SendFailure(reason: .authenticationRejected, message: "535 Bad credentials")
    try await store.recordSendFailure(two, rejected, at: at(2))
    #expect(try await store.dueOutboxEntries(of: world.first.id, at: at(700)).isEmpty)
    #expect(try await store.outbox(of: world.first.id).allSatisfy { $0.accountHold != nil })
    #expect(
      try await store.dueOutboxEntries(of: world.second.id, at: at(700)).map(\.id) == [elsewhere])
    #expect(try await store.sentSettings(of: world.second.id).hold == nil)
    try await store.releaseSendingHold(of: world.first.id)
    #expect(
      try await store.dueOutboxEntries(of: world.first.id, at: at(700)).map(\.id)
        == [one, two, three])
  }

  /// The failures that count towards the bound: a temporary refusal the server answered counts
  /// and the first one's time is kept; no answer, a rejected password and permanent refusals do
  /// not count; sending again a message that may have been sent clears both.
  @Test func answeredTemporaryFailuresAreCounted() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let id = try await world.queue(world.first, "Counted")
    let other = try await world.queue(world.second, "Not counted")

    func fail(_ failure: SendFailure, at seconds: Double) async throws -> OutboxEntry {
      try await store.beginAttempt(id, at: at(seconds))
      try await store.recordSendFailure(id, failure, at: at(seconds), retryAfter: at(seconds + 60))
      return try #require(await store.outboxEntry(id))
    }

    let offline = SendFailure(reason: .noAnswer, message: "No connection")
    var entry = try await fail(offline, at: 10)
    #expect(entry.failureCount == 0 && entry.firstFailureAt == nil)
    #expect(entry.lastError == offline && entry.lastErrorAt == at(10) && entry.retryAfter == at(70))

    entry = try await fail(SendingWorld.temporary, at: 100)
    #expect(entry.failureCount == 1 && entry.firstFailureAt == at(100))
    let limit = SendFailure(
      reason: .recipientLimit, message: "452 Too many recipients", acceptedRecipients: 50,
      limit: 50)
    entry = try await fail(limit, at: 200)
    #expect(entry.failureCount == 2 && entry.firstFailureAt == at(100))
    #expect(entry.lastError?.acceptedRecipients == 50)

    entry = try await fail(offline, at: 300)
    #expect(entry.failureCount == 2 && entry.firstFailureAt == at(100))
    #expect(entry.lastError?.reason == .noAnswer)
    entry = try await fail(SendFailure(reason: .tooLarge, message: "552", limit: 1_000), at: 400)
    #expect(entry.failureCount == 2 && entry.firstFailureAt == at(100))
    entry = try await fail(
      SendFailure(reason: .authenticationRejected, message: "535"), at: 500)
    #expect(entry.failureCount == 2 && entry.attemptCount == 6)
    #expect(entry.accountHold?.since == at(500))
    try await store.releaseSendingHold(of: world.first.id)

    // The answer to the end of data lost, then the user sends it again: a fresh start.
    try await store.beginAttempt(id, at: at(600))
    try await store.markEndOfData(id)
    try await store.markMayHaveBeenSent(id, at: at(600))
    #expect(try await store.outboxEntry(id)?.failureCount == 2)
    try await store.sendAgain(id)
    entry = try #require(await store.outboxEntry(id))
    #expect(entry.state == .queued && entry.failureCount == 0 && entry.firstFailureAt == nil)
    #expect(entry.lastError == nil && entry.attemptCount == 0 && entry.retryAfter == nil)
    #expect(try await store.outboxEntry(other)?.failureCount == 0)
  }

  /// Every transition is one transaction: a failure at its end (after all its writes) leaves
  /// the store as it was, the entry in its state, no draft, Sent copy or hold half made.
  @Test(arguments: OutboxTransition.allCases)
  func aTransitionThatFailsChangesNothing(_ transition: OutboxTransition) async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let sent = try world.sent(world.first)
    // Something in every table first, in both accounts.
    for account in [world.first, world.second] {
      try await world.entry(in: .waiting, of: account, "Background")
      try await store.createDraft(DraftContent(subject: "Draft"), for: account.id, at: start)
    }

    let id: OutboxEntryID?
    let call: @Sendable () async throws -> Void
    switch transition {
    case .queue:
      id = nil
      call = { try await world.queue(world.first, "New") }
    case .beginAttempt:
      let entry = try await world.entry(in: .queued, of: world.first)
      (id, call) = (entry, { try await store.beginAttempt(entry, at: start) })
    case .markEndOfData:
      let entry = try await world.entry(in: .sending, of: world.first)
      (id, call) = (entry, { try await store.markEndOfData(entry) })
    case .recordFailure:
      let entry = try await world.entry(in: .sending, of: world.first)
      let rejected = SendFailure(reason: .authenticationRejected, message: "535")
      (id, call) = (entry, { try await store.recordSendFailure(entry, rejected, at: start) })
    case .markMayHaveBeenSent:
      let entry = try await world.entry(in: .awaitingAnswer, of: world.first)
      (id, call) = (entry, { try await store.markMayHaveBeenSent(entry, at: start) })
    case .settleInterrupted:
      let entry = try await world.entry(in: .awaitingAnswer, of: world.first)
      (id, call) = (
        entry, { try await store.settleInterruptedSends(of: world.first.id, at: start) }
      )
    case .sendAgain:
      let entry = try await world.entry(in: .mayHaveBeenSent, of: world.first)
      (id, call) = (entry, { try await store.sendAgain(entry) })
    case .recordSent:
      let entry = try await world.entry(in: .awaitingAnswer, of: world.first, bcc: true)
      (id, call) = (
        entry, { try await store.recordSent(entry, at: start, copy: .append(to: sent)) }
      )
    case .fileSentCopy:
      let entry = try await world.entry(in: .sentCopyWaiting, of: world.first)
      (id, call) = (entry, { try await store.fileSentCopy(entry, as: .append(to: sent)) })
    case .returnToDrafts:
      let entry = try await world.entry(in: .waiting, of: world.first, bcc: true)
      let refused = SendFailure(
        reason: .recipientRefused, message: "550 No such user", address: "friend@example.org")
      (id, call) = (entry, { try await store.returnToDrafts(entry, reason: refused, at: start) })
    case .discard:
      let entry = try await world.entry(in: .queued, of: world.first)
      (id, call) = (entry, { try await store.discardOutboxEntry(entry) })
    }
    let state = try await id.asyncMap { try await store.outboxEntry($0)?.state }
    let before = try await world.snapshot()

    struct Injected: Error {}
    store.outboxTestHook.withLock { hook in
      hook = { reached in if reached == transition { throw Injected() } }
    }
    await #expect(throws: Injected.self) { try await call() }
    store.outboxTestHook.withLock { $0 = nil }

    #expect(try await world.snapshot() == before)
    if let id { #expect(try await store.outboxEntry(id)?.state == state) }
    try await world.expectNoOrphans()
    // Without the failure, the same call goes through.
    try await call()
    #expect(try await world.snapshot() != before)
    try await world.expectNoOrphans()
  }

  /// The outbox can be observed: a value now, and one after each change, of its account only.
  @Test func outboxIsObserved() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let scheduler = DeliverySignallingScheduler()
    var deliveries = scheduler.deliveries.makeAsyncIterator()
    var values = world.store.observeOutbox(of: world.first.id, scheduling: scheduler)
      .makeAsyncIterator()
    #expect(try await values.next()?.isEmpty == true)
    _ = await deliveries.next()

    let id = try await world.queue(world.first, "Observed")
    _ = await deliveries.next()
    // An unchanged list is not delivered again.
    try await world.queue(world.second, "Not here")
    #expect(try await values.next()?.map(\.id) == [id])
    try await world.store.beginAttempt(id, at: start)
    #expect(try await values.next()?.map(\.state) == [.sending])
    // The full list is always observed through the public call too.
    var current = world.store.observeOutbox(of: world.second.id).makeAsyncIterator()
    #expect(try await current.next()?.map(\.message.subject) == ["Not here"])
  }
}

extension Optional {
  fileprivate func asyncMap<T>(_ transform: (Wrapped) async throws -> T?) async rethrows -> T? {
    guard let self else { return nil }
    return try await transform(self)
  }
}

/// A stored failure whose reason this build does not know, as a later build may write one.
@Suite struct UnknownFailureReasonTests {
  /// A reason a later build wrote is read as a permanent refusal with what was stored besides;
  /// reading the outbox, the drafts and the Sent settings never fails for it. Values that are
  /// not stored failures still fail as corrupt.
  @Test func anUnknownReasonIsReadAsAPermanentRefusal() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let account = world.first.id
    let waiting = try await world.entry(in: .waiting, of: world.first, "Waiting")
    let returning = try await world.entry(in: .queued, of: world.first, "Returned")
    let refused = SendFailure(
      reason: .recipientRefused, message: "550 No such user", address: "nobody@example.org")
    let draft = try await store.returnToDrafts(returning, reason: refused, at: SendingWorld.start)
    let rejected = SendFailure(reason: .authenticationRejected, message: "535 Rejected")
    try await store.holdSending(of: account, rejected, at: SendingWorld.start)

    func stored(_ failure: SendFailure) throws -> String {
      try Rows.encodeFailure(failure).replacingOccurrences(
        of: "\"\(failure.reason.rawValue)\"", with: "\"aReasonFromALaterBuild\"")
    }
    let entryError = try #require(try await store.outboxEntry(waiting)?.lastError)
    let lastError = try stored(entryError)
    let returnReason = try stored(refused)
    let holdReason = try stored(rejected)
    #expect(lastError.contains("aReasonFromALaterBuild"))
    try await store.writer.write { db in
      try db.execute(
        sql: "UPDATE outboxEntry SET lastError = ? WHERE id = ?",
        arguments: [lastError, waiting.rawValue])
      try db.execute(
        sql: "UPDATE draft SET returnReason = ? WHERE id = ?",
        arguments: [returnReason, draft.rawValue])
      try db.execute(
        sql: "UPDATE accountSending SET holdReason = ? WHERE accountId = ?",
        arguments: [holdReason, account.rawValue.uuidString])
    }

    let held = SendFailure(reason: .permanent, message: "535 Rejected")
    let entry = try #require(try await store.outbox(of: account).first { $0.id == waiting })
    #expect(entry.lastError == SendFailure(reason: .permanent, message: entryError.message))
    #expect(entry.accountHold?.failure == held)
    #expect(try await store.outboxEntry(waiting) == entry)
    let expected = SendFailure(
      reason: .permanent, message: "550 No such user", address: "nobody@example.org")
    #expect(try await store.draft(draft)?.returned?.reason == expected)
    #expect(try await store.drafts(of: account).map { $0.returned?.reason } == [expected])
    #expect(try await store.sentSettings(of: account).hold?.failure == held)

    // Not a stored failure at all: corrupt.
    try await store.writer.write { db in
      try db.execute(
        sql: "UPDATE draft SET returnReason = ? WHERE id = ?",
        arguments: ["{\"message\":\"no reason\"}", draft.rawValue])
    }
    await #expect(throws: MailStoreError.self) { try await store.draft(draft) }
  }
}
