import Foundation
import MailModel
import MailProvider
import MailStore
import Synchronization

/// Sending the account's outbox (0026), and filing the Sent copies of what it sent.
///
/// ## When
/// The syncing process sends an account's outbox before each pass, and between passes as soon as
/// it learns of a message to send: one queued through the engine (``AccountSyncer/sendSoon()``,
/// which ``SyncEngine/sendPendingOperations(of:)`` and ``SyncEngine/record(_:on:)`` call), one the
/// check of the queue (``SyncPolicy/pendingOperationCheckInterval``) finds queued by another
/// process, and a waiting message whose time has come (``MailModel/OutboxEntry/retryAfter``). It
/// does so in any state of the account's sync (a pass that failed, a sign-in to the incoming
/// server that waits for the user): sending needs only the outgoing server. One run sends each
/// due message of the account once, oldest first; a message that waits (in backoff, for the user,
/// or because it may have been sent) never holds back a later one. An engine that stops after
/// one pass runs it once more, for the messages asked for since (queued, or sent again), and
/// only those (``AccountSyncer/sendWhatWasRecordedSinceLastRun()``).
///
/// Before anything is sent, a run settles what a crash interrupted
/// (``MailStore/MailDatabase/settleInterruptedSends(of:at:)``): this process holds the data
/// directory's lock, so no other attempt is in flight, and none of its own (``outboxRunning``).
///
/// ## One attempt
/// Each step is saved before its effect can happen (``MailModel/OutboxState``): the attempt
/// begins (`sending`), then the provider calls its `beforeCommitting` moment just before the end
/// of data, which saves `awaitingAnswer`; a failure to save stops the submission there, unsent.
/// Then the outcome, looked at before the failure's category:
/// - accepted: sent. The Sent copy follows the account's mode (``MailModel/SentCopyMode``): a
///   local copy at once and an append through the queue of pending operations (0020), or a wait
///   for a Sent mailbox when the account has none; nothing when the provider files the copy
///   itself (a targeted sync of Sent follows between passes) or copies are off. A reply marks
///   its original answered, through the queue.
/// - may have been accepted: `mayHaveBeenSent`, never sent again by itself. Where the provider
///   files sent mail itself, each sync of Sent from then on looks there for a copy with its
///   Message-ID, shown as evidence and never acted on (``lookForSentCopies(in:)``).
/// - not sent, by category: one that waits (no answer, a credential that cannot be read now) is
///   tried again after sync's backoff, for as long as it takes, never counted; a refusal for now
///   counts towards the bound (``SyncPolicy/returnAfterRefusals`` and
///   ``SyncPolicy/returnAfterRefusalAge``), and the refusal that reaches it returns the message as
///   a draft with that reason; one that needs the user holds the whole account's sending
///   (``MailModel/SendingHold``) until the user acts (an update of the account, or a sync naming
///   it); a permanent refusal returns the message as a draft with the reason.
///
/// After the end of data was marked, the store takes only the server's refusal of the end of
/// data as proof that a message is unsent; any other "not sent" the provider reports from there
/// is recorded as "may have been sent", which never sends a message twice.
extension AccountSyncer {
  /// The saved steps of an attempt where tests simulate a crash (``outboxHook``).
  enum OutboxStep: Hashable, Sendable {
    /// The attempt began (`sending` saved), before the submission.
    case attemptBegun
    /// The end of data was marked (`awaitingAnswer` saved), before it is written.
    case endOfDataMarked
    /// The submission answered, before its outcome is saved.
    case answered
    /// The outcome is saved (sent, waiting, may have been sent, returned).
    case outcomeSaved
  }

  /// How one attempt ended, for the run.
  enum AttemptEnd: Equatable {
    /// The server accepted the message; its copy follows `mode`.
    case sent(SentCopyMode)
    /// The message is not sent (it waits, or was returned).
    case unsent
    /// The message may have been sent: it waits for the user.
    case mayHaveBeenSent
    /// The account's sending is held for the user.
    case held
  }

  /// For tests: sets ``outboxHook``.
  func setOutboxHook(_ hook: (@Sendable (OutboxStep) throws -> Void)?) {
    outboxHook = hook
  }

  /// Whether the outbox is to be sent at `now`: asked for, or a message's time has come.
  func outboxDue(at now: Date) -> Bool {
    outboxRequested || (outboxWakeAt.map { now >= $0 } ?? false)
  }

  /// The user acted for the account (updated it, or synced it by name): the next run releases
  /// the hold on its sending and tries its waiting messages at once.
  func userActedForOutbox() {
    outboxUserActed = true
    outboxRequested = true
  }

  // MARK: Running the outbox

  /// Sends the account's due messages, oldest first (see the type's documentation), then
  /// publishes the outbox and plans the next run (``outboxWakeAt``). A failure of the local
  /// store ends the run and tries again after sync's backoff.
  ///
  /// - Parameters:
  ///   - syncingSent: Whether a message the provider files in Sent itself is followed by a
  ///     targeted sync of Sent (between passes; before a pass, the pass syncs it).
  ///   - askedForOnly: Whether the run tries only the messages asked to go now
  ///     (``isAskedFor(_:)``), and neither settles attempts nor releases a hold: the last look
  ///     (``sendWhatWasRecordedSinceLastRun()``).
  /// - Throws: `CancellationError`; a ``MailStore/SimulatedCrash`` from a hook.
  func sendOutbox(syncingSent: Bool = false, askedForOnly: Bool = false) async throws {
    guard !outboxRunning else {
      outboxRequested = true
      return
    }
    outboxRunning = true
    defer { outboxRunning = false }
    outboxRequested = false
    let attempted: Bool
    do {
      attempted = try await runOutbox(syncingSent: syncingSent, askedForOnly: askedForOnly)
      outboxRetryAttempt = 0
    } catch {
      await publishOutbox()
      if Task.isCancelled || error is CancellationError || error is SimulatedCrash { throw error }
      // The local store failed: tried again after sync's backoff.
      backOffOutbox()
      return
    }
    await publishOutbox()
    await planOutbox(afterAttempting: attempted)
  }

  /// Sends the outbox between passes; ends quietly when cancelled.
  func sendOutboxBetweenPasses(syncingSent: Bool) async {
    do {
      try await sendOutbox(syncingSent: syncingSent)
    } catch {
      // Cancelled: the loop ends.
    }
  }

  /// Looks at the outbox for messages to send now (another process queued one, or the user sent
  /// one again), without sending: the loop sends them when it finds any.
  func checkOutbox() async {
    await planOutbox(afterAttempting: true)
  }

  /// Whether `entry` was asked to go now rather than waiting for its time: queued (a new
  /// message, or one the user sent again after it may have been sent), or waiting with no
  /// retry time (the user sent it again, or released the account's hold). An attempt that
  /// failed and proved the message unsent always leaves it waiting for a time or for the user
  /// (the account's hold), so a message the last run failed on is never asked for.
  static func isAskedFor(_ entry: OutboxEntry) -> Bool {
    switch entry.state {
    case .queued: true
    case .waiting: entry.retryAfter == nil && entry.accountHold == nil
    case .sending, .awaitingAnswer, .mayHaveBeenSent, .sentCopyWaiting: false
    }
  }

  /// Whether the outbox holds a message to send that was asked for since this process's last
  /// run (``isAskedFor(_:)``), with the account's sending not held.
  func outboxHoldsMessagesAskedFor() async -> Bool {
    guard context.bodies != nil,
      let due = try? await database.dueOutboxEntries(of: id, at: context.clock.now)
    else { return false }
    return due.contains(where: Self.isAskedFor)
  }

  /// - Returns: Whether any message was tried.
  private func runOutbox(syncingSent: Bool, askedForOnly: Bool) async throws -> Bool {
    // Without a bodies directory there is no file to send, and no lock of the data directory:
    // another process may be sending, so nothing is settled either.
    guard let bodies = context.bodies else { return false }
    // The last look leaves the user's release of a hold, and attempts left in flight, to the
    // next run: it sends only what was asked for.
    if outboxUserActed && !askedForOnly {
      outboxUserActed = false
      if try await database.sentSettings(of: id).hold != nil {
        try await database.releaseSendingHold(of: id)
      }
      // Asked for: waiting messages do not wait for their backoff.
      for entry in try await database.outbox(of: id)
      where entry.state == .waiting && entry.retryAfter != nil {
        try await ignoringGone { try await self.database.sendAgain(entry.id) }
      }
    }
    let entries = try await database.outbox(of: id)
    if !askedForOnly,
      entries.contains(where: { $0.state == .sending || $0.state == .awaitingAnswer })
    {
      // Interrupted by a crash (no attempt of this process is in flight).
      try await database.settleInterruptedSends(of: id, at: context.clock.now)
    }
    try await fileWaitingSentCopies(entries)
    // Shows what is about to be sent (settled, or queued by another process).
    await publishOutbox()
    var tried = Set<OutboxEntryID>()
    var filedByProvider = false
    var mayHaveBeenFiled = false
    while true {
      try Task.checkCancellation()
      let due = try await database.dueOutboxEntries(of: id, at: context.clock.now)
      guard
        let entry = due.first(where: {
          !tried.contains($0.id) && (!askedForOnly || Self.isAskedFor($0))
        })
      else { break }
      tried.insert(entry.id)
      let end: AttemptEnd
      do {
        end = try await attempt(entry, bodies)
      } catch let error where Self.isGone(error) {
        _ = error
        // Discarded or returned by the user meanwhile.
        continue
      }
      if end == .sent(.providerFiles) { filedByProvider = true }
      if end == .mayHaveBeenSent && provider.filesSentMessagesItself { mayHaveBeenFiled = true }
      await publishOutbox()
    }
    // A copy the provider filed shows at once; one of a message that may have been sent is
    // looked for (``lookForSentCopies(in:)``).
    if (filedByProvider || mayHaveBeenFiled) && syncingSent { await syncSentMailbox() }
    return !tried.isEmpty
  }

  /// Plans the next run: at once for a queued message, else when the first waiting one is due;
  /// none while the account's sending is held or nothing waits.
  private func planOutbox(afterAttempting attempted: Bool) async {
    guard context.bodies != nil else {
      outboxWakeAt = nil
      return
    }
    let now = context.clock.now
    guard let entries = try? await database.outbox(of: id) else {
      backOffOutbox()
      return
    }
    let wake = entries.filter { $0.accountHold == nil }.compactMap { entry -> Date? in
      switch entry.state {
      case .queued: now
      case .waiting: entry.retryAfter ?? now
      case .sending, .awaitingAnswer, .mayHaveBeenSent, .sentCopyWaiting: nil
      }
    }.min()
    if let wake, wake <= now, !attempted {
      // Due, yet a run that just looked tried nothing: never a busy loop.
      backOffOutbox()
      return
    }
    outboxWakeAt = wake
  }

  /// Tries the outbox again after sync's backoff, after the local store failed.
  private func backOffOutbox() {
    outboxRetryAttempt += 1
    let delay = context.policy.retryDelay(attempt: outboxRetryAttempt, random: context.random())
    outboxWakeAt = context.clock.now.addingTimeInterval(delay)
  }

  // MARK: One attempt

  /// What the moment before the end of data saw, from the provider's call.
  private final class Commitment: Sendable {
    /// Whether the end of data was marked.
    let marked = Mutex(false)
    /// Whether a hook simulated a crash there.
    let crashed = Mutex(false)
  }

  /// One attempt at one message (see the type's documentation).
  private func attempt(_ entry: OutboxEntry, _ bodies: BodyStore) async throws -> AttemptEnd {
    let file = bodies.outgoingFileURL(entry.file)
    let started = context.clock.now
    guard Self.fileIsThere(file, size: entry.file.size) else {
      let failure = SendFailure(
        reason: .fileMissing,
        message: "The message's file is missing or damaged on this device; it cannot be sent.")
      try await database.returnToDrafts(entry.id, reason: failure, at: started)
      try? await bodies.collectOutgoingFiles(account: id)
      return .unsent
    }
    try await database.beginAttempt(entry.id, at: started)
    try outboxHook?(.attemptBegun)
    let database = self.database
    let hook = outboxHook
    let entryID = entry.id
    let commitment = Commitment()
    let result = await provider.submit(
      OutgoingMessageFile(
        file: file, byteCount: Int(entry.file.size),
        hasNonASCIIAddresses: entry.message.requiresUTF8,
        contains8BitBytes: Self.contains8BitBytes(file)),
      envelope: SubmissionEnvelope(
        sender: entry.message.sender, recipients: entry.message.recipients)
    ) {
      try await database.markEndOfData(entryID)
      commitment.marked.withLock { $0 = true }
      do {
        try hook?(.endOfDataMarked)
      } catch {
        commitment.crashed.withLock { $0 = true }
        throw error
      }
    }
    if commitment.crashed.withLock({ $0 }) { throw SimulatedCrash() }
    try outboxHook?(.answered)
    let now = context.clock.now
    await saveSizeLimit(result.server)
    let end = try await record(
      result.outcome, of: entry, marked: commitment.marked.withLock { $0 }, at: now)
    try outboxHook?(.outcomeSaved)
    return end
  }

  /// Saves what the submission answered.
  private func record(
    _ outcome: SubmissionOutcome, of entry: OutboxEntry, marked: Bool, at now: Date
  ) async throws -> AttemptEnd {
    switch outcome {
    case .accepted:
      // Only after the moment before the end of data, by the provider's contract.
      if !marked { try await database.markEndOfData(entry.id) }
      let settings = try await database.sentSettings(of: id)
      let mode = sentCopyMode(settings)
      let copy: SentCopyDisposition
      switch mode {
      case .append: copy = settings.sentMailbox.map { .append(to: $0) } ?? .waitForMailbox
      case .providerFiles, .none: copy = .none
      }
      try await database.recordSent(entry.id, at: now, copy: copy)
      if case .append = copy { operationsRequested = true }
      await markOriginalAnswered(entry.message)
      try? await context.bodies?.collectOutgoingFiles(account: id)
      return .sent(mode)

    case .mayHaveBeenAccepted(let failure):
      // Whatever the failure's category: never sent again without the user (0026).
      if !marked { try await database.markEndOfData(entry.id) }
      try await database.markMayHaveBeenSent(
        entry.id,
        SendFailure(
          reason: .answerLost,
          message: "The server did not answer the end of the message, which it may have "
            + "accepted: \(Self.describe(failure))"),
        at: now)
      return .mayHaveBeenSent

    case .notSent(let failure):
      return try await recordUnsent(failure, of: entry, marked: marked, at: now)
    }
  }

  /// Saves a failure the provider proved unsent.
  private func recordUnsent(
    _ failure: OutgoingFailure, of entry: OutboxEntry, marked: Bool, at now: Date
  ) async throws -> AttemptEnd {
    let reason = Self.sendFailure(failure)
    if marked && !reason.refusesEndOfData {
      // After the mark the store takes only a refusal of the end of data as proof: the safe
      // side, never a second copy.
      try await database.markMayHaveBeenSent(entry.id, reason, at: now)
      return .mayHaveBeenSent
    }
    let retryAfter = now.addingTimeInterval(
      context.policy.retryDelay(attempt: entry.attemptCount + 1, random: context.random()))
    switch failure.category {
    case .waits:
      // Being offline: never counted, never returned.
      try await database.recordSendFailure(entry.id, reason, at: now, retryAfter: retryAfter)
      return .unsent
    case .refusedForNow:
      if reachesBound(entry, at: now) {
        try await database.returnToDrafts(entry.id, reason: reason, at: now)
        try? await context.bodies?.collectOutgoingFiles(account: id)
        return .unsent
      }
      try await database.recordSendFailure(entry.id, reason, at: now, retryAfter: retryAfter)
      return .unsent
    case .needsUser:
      // Due at once when the user releases the hold. A rejected password holds the account in
      // the same transaction; anything else holds it right after.
      try await database.recordSendFailure(entry.id, reason, at: now)
      if reason.reason != .authenticationRejected {
        try await database.holdSending(of: id, reason, at: now)
      }
      return .held
    case .permanent:
      try await database.returnToDrafts(entry.id, reason: reason, at: now)
      try? await context.bodies?.collectOutgoingFiles(account: id)
      return .unsent
    }
  }

  /// Whether one more counted refusal of `entry` at `now` reaches the bound: at least
  /// ``SyncPolicy/returnAfterRefusals`` of them, the first at least
  /// ``SyncPolicy/returnAfterRefusalAge`` ago.
  private func reachesBound(_ entry: OutboxEntry, at now: Date) -> Bool {
    let count = entry.failureCount + 1
    let first = entry.firstFailureAt ?? now
    return count >= max(context.policy.returnAfterRefusals, 1)
      && now.timeIntervalSince(first) >= context.policy.returnAfterRefusalAge.timeInterval
  }

  /// Saves the size limit the outgoing server announced, when it changed.
  private func saveSizeLimit(_ server: OutgoingServerInfo?) async {
    guard let server else { return }
    let limit = server.sizeLimit.flatMap { $0 > 0 ? Int64($0) : nil }
    guard let settings = try? await database.sentSettings(of: id),
      settings.outgoingSizeLimit != limit
    else { return }
    try? await database.setOutgoingSizeLimit(limit, for: id)
  }

  /// Marks the original of a reply answered, through the queue (0020), once the reply is sent.
  private func markOriginalAnswered(_ message: OutboxMessage) async {
    guard message.kind == .reply || message.kind == .replyAll,
      let original = message.originalMessage
    else { return }
    // The original may be gone, or be a copy no action applies to: nothing to mark then.
    if (try? await database.record(.setFlag(.answered, true), on: [original])) != nil {
      operationsRequested = true
    }
  }

  // MARK: Sent copies

  /// The account's Sent-copy mode: the user's choice, else the provider kind's default.
  func sentCopyMode(_ settings: SentSettings) -> SentCopyMode {
    settings.copyMode ?? (provider.filesSentMessagesItself ? .providerFiles : .append)
  }

  /// Files the Sent copies that waited for a Sent mailbox, once the account has one (or once
  /// the mode no longer appends a copy).
  func fileWaitingSentCopies(_ entries: [OutboxEntry]? = nil) async throws {
    var entries = entries
    if entries == nil { entries = try await database.outbox(of: id) }
    let waiting = (entries ?? []).filter { $0.state == .sentCopyWaiting }
    guard !waiting.isEmpty else { return }
    let settings = try await database.sentSettings(of: id)
    let copy: SentCopyDisposition
    switch sentCopyMode(settings) {
    case .append:
      guard let sent = settings.sentMailbox else { return }
      copy = .append(to: sent)
    case .providerFiles, .none:
      copy = .none
    }
    for entry in waiting {
      try await ignoringGone { _ = try await self.database.fileSentCopy(entry.id, as: copy) }
    }
    if case .append = copy { operationsRequested = true }
    try? await context.bodies?.collectOutgoingFiles(account: id)
    await publishOutbox()
  }

  /// A targeted sync of the account's Sent mailbox, after a message whose copy the provider
  /// files itself was sent (the copy shows without waiting for the next pass), or may have been
  /// (its copy is looked for at once). A failure is left to the next pass.
  private func syncSentMailbox() async {
    guard let sent = try? await database.sentSettings(of: id).sentMailbox,
      let mailbox = try? await database.mailboxes(of: id).first(where: { $0.id == sent })?.mailbox
    else { return }
    let saved = passState
    passState = PassState()
    defer { passState = saved }
    guard let started = try? await syncMailbox(mailbox, storedCount: nil) else { return }
    await lookForSentCopies(in: [mailbox.id: started])
  }

  /// Looks in the account's Sent mailbox for the copies of its messages that may have been sent,
  /// once a sync brought Sent up to date (`synced`: the mailboxes brought up to date, with when
  /// their sync began), and publishes the outbox when that changed what it shows. Evidence only
  /// (0026): it records what it found with each message
  /// (``MailModel/OutboxEntry/sentCopyEvidence``) and never changes its state, never sends,
  /// marks sent or discards anything.
  ///
  /// Only for an account whose provider files sent mail itself: for any other, the client puts
  /// the copy in Sent only after the server accepted a message, so a copy there would prove
  /// nothing new, and no look is made. It reads what the sync of Sent stored, matching the
  /// `Message-ID` as a Sent copy's append is proven (``resolveMoves(in:into:)``): no command of
  /// its own goes to the server. A Sent mailbox that was not brought up to date (offline, a
  /// failed sync, none known) is no look: what was recorded before stays, and a message never
  /// looked for stays not known. One look per pass at most; none without such a message.
  func lookForSentCopies(in synced: [MailboxID: Date]) async {
    guard provider.filesSentMessagesItself, !synced.isEmpty,
      let sent = try? await database.sentSettings(of: id).sentMailbox,
      let started = synced[sent]
    else { return }
    guard
      let changed = try? await database.recordSentCopyLook(
        of: id, in: sent, syncStartedAt: started),
      !changed.isEmpty
    else { return }
    await publishOutbox()
  }

  /// Sends a Sent copy's append (``MailStore/PendingOperation/Kind/append``), with the same
  /// proof as a move (0020): the Sent mailbox's next UID is saved with its validity before the
  /// append is sent, and when the server does not name the new UID (no UIDPLUS, a lost answer, a
  /// crash), the sync of Sent takes the first message above that bound with the copy's
  /// Message-ID for it (``resolveMoves(in:into:)``). With no such message, the copy is appended
  /// again, once (``maxResends``); a second miss keeps it on this device only, reported, so a
  /// lost answer never makes a second copy unseen.
  ///
  /// A refusal for good keeps the copy on this device only, with the server's answer; a Sent
  /// mailbox the server says does not exist drops the append as
  /// ``MailStore/UndoReason/mailboxGone`` (the store keeps the copy); anything else is handled as
  /// for any operation.
  func sendAppend(_ operation: PendingOperation, to sent: Mailbox) async throws -> SendOutcome {
    let progress = MoveProgress(operation.progress)
    switch progress?.step {
    case nil:
      return try await startAppend(operation, to: sent, resends: nil)
    case .restart:
      return try await startAppend(operation, to: sent, resends: progress?.resends)
    case .sent:
      // Sent before, without an answer (a lost answer, or a crash): Sent's sync decides.
      if let progress {
        try await save(progress.with(step: .awaiting, inSource: true), of: operation)
      }
      return .waiting
    case .awaiting:
      return .waiting
    case .copied:
      guard let progress, let newUID = progress.newUID else { return .waiting }
      return try await completeAppend(
        operation, StoredUID(uid: newUID, uidValidity: progress.targetValidity))
    }
  }

  /// Records an append as done, with the copy's UID: the local copy becomes the server's
  /// message, and its file is let go.
  private func completeAppend(_ operation: PendingOperation, _ uid: StoredUID) async throws
    -> SendOutcome
  {
    let outcome = try await complete(operation, uid)
    if outcome == .progressed { appendsSettled = true }
    return outcome
  }

  /// Deletes the files of Sent copies the server now holds (``appendsSettled``).
  func collectSettledCopies() async {
    guard appendsSettled else { return }
    appendsSettled = false
    try? await context.bodies?.collectOutgoingFiles(account: id)
  }

  private func startAppend(_ operation: PendingOperation, to sent: Mailbox, resends: Int?)
    async throws -> SendOutcome
  {
    guard let bodies = context.bodies,
      let copy = try await database.sentCopyFile(of: operation.messageID)
    else { return .waiting }
    let session = try await usableSession()
    let bound: (validity: UInt32, next: UInt32)
    do {
      bound = try await targetBound(sent, session)
    } catch let error as MailProviderError {
      return try await fail(operation, error, target: nil)
    }
    let progress = MoveProgress(
      mode: .append, step: .sent, targetValidity: bound.validity, targetNext: bound.next,
      inSource: true, resends: resends)
    guard try await save(progress, of: operation) else { return .progressed }
    try operationHook?(.progressSaved)
    let received = try await database.storedHeader(of: operation.messageID)?.receivedDate
    let newUID: NewUID
    do {
      newUID = try await usableSession().appendMessage(
        from: bodies.outgoingFileURL(copy), to: sent.path, flags: .seen, receivedDate: received)
    } catch let error as MailProviderError {
      switch error.kind {
      case .permanent, .unsupported, .messageTooLarge:
        // Refused for good: kept on this device only, never removed locally (0026).
        if error.sessionEnded { await closeSession() }
        try await database.keepSentCopyOnDevice(
          operation.id, serverAnswer: error.detail, at: context.clock.now)
        return .progressed
      default:
        // A failure that may pass leaves the progress `sent`: the next run looks for the copy.
        return try await fail(operation, error, target: nil)
      }
    }
    try operationHook?(.answered)
    if case .reported(let validity, let uid) = newUID, validity.uidValidity == bound.validity {
      return try await completeAppend(
        operation, StoredUID(uid: uid, uidValidity: bound.validity))
    }
    try await save(progress.with(step: .awaiting, inSource: true), of: operation)
    return .waiting
  }

  // MARK: Status

  /// Publishes the account's outbox, returned messages, kept Sent copies and hold. Each call
  /// reads the store; only the newest read is published, so a slower, older read never
  /// replaces a newer one.
  func publishOutbox() async {
    outboxPublishGeneration += 1
    let generation = outboxPublishGeneration
    guard let entries = try? await database.outbox(of: id),
      let drafts = try? await database.drafts(of: id),
      let kept = try? await database.sentCopiesKeptOnDevice(of: id),
      let settings = try? await database.sentSettings(of: id),
      generation == outboxPublishGeneration
    else { return }
    let returned = drafts.compactMap { draft in
      draft.returned.map {
        ReturnedDraft(
          draftID: draft.id, subject: draft.content.subject, to: draft.content.to,
          reason: $0.reason, returnedAt: $0.returnedAt)
      }
    }.sorted { $0.returnedAt < $1.returnedAt }
    let status = OutboxStatus(
      entries: entries, returned: returned, keptSentCopies: kept, hold: settings.hold)
    hub.update(id) { $0.outbox = status }
  }

  // MARK: Helpers

  /// The failure the store keeps for a provider's failure.
  static func sendFailure(_ failure: OutgoingFailure) -> SendFailure {
    let message = describe(failure)
    switch failure.reason {
    case .noAnswer, .credentialUnavailable, .stoppedBeforeCommitting:
      return SendFailure(reason: .noAnswer, message: message)
    case .refused(let temporary):
      return SendFailure(reason: temporary ? .temporary : .permanent, message: message)
    case .recipientRefused(let address, let temporary):
      return SendFailure(
        reason: temporary ? .recipientRefusedForNow : .recipientRefused,
        message: "The server refused the recipient \(address): \(message)", address: address)
    case .recipientLimit(let accepted, let limit):
      let took = "accepted \(accepted) recipient\(accepted == 1 ? "" : "s") and refused more"
      let most = limit.map { " (it takes at most \($0) in one message)" } ?? ""
      return SendFailure(
        reason: .recipientLimit, message: "The server \(took)\(most): \(message)",
        acceptedRecipients: accepted, limit: limit.map(Int64.init))
    case .tooLarge(let limit):
      return SendFailure(reason: .tooLarge, message: message, limit: limit.map(Int64.init))
    case .authenticationRejected, .credentialsMissing, .notOffered(.signInMethod):
      // The sign-in cannot succeed until the user acts.
      return SendFailure(reason: .authenticationRejected, message: message)
    case .notConfigured, .notOffered, .invalidRequest:
      return SendFailure(reason: .permanent, message: message)
    }
  }

  /// The provider's description of a failure, with the server's answer when it says more.
  static func describe(_ failure: OutgoingFailure) -> String {
    guard let text = failure.serverText, !text.isEmpty, !failure.detail.contains(text) else {
      return failure.detail
    }
    return "\(failure.detail) (\(text))"
  }

  /// Whether `error` says the entry left the outbox, or is in a state the user chose meanwhile.
  static func isGone(_ error: any Error) -> Bool {
    switch error as? OutgoingMailError {
    case .outboxEntryNotFound, .transitionNotAllowed: true
    default: false
    }
  }

  /// Runs a transition, ignoring that the entry is gone (see ``isGone(_:)``).
  private func ignoringGone(_ body: () async throws -> Void) async throws {
    do {
      try await body()
    } catch let error where Self.isGone(error) {
      _ = error
    }
  }

  /// Whether the file holds a byte above 127 (8-bit content, which needs the server's
  /// 8BITMIME); `true` when it cannot be read, so the provider looks for itself.
  private static func contains8BitBytes(_ url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return true }
    defer { try? handle.close() }
    while true {
      guard let chunk = try? handle.read(upToCount: 64 * 1024) else { return true }
      if chunk.isEmpty { return false }
      if chunk.contains(where: { $0 > 0x7F }) { return true }
    }
  }

  /// Whether the message's file is there, with the size the store recorded.
  private static func fileIsThere(_ url: URL, size: Int64) -> Bool {
    guard let found = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
      found.isRegularFile == true, let bytes = found.fileSize
    else { return false }
    return Int64(bytes) == size
  }
}
