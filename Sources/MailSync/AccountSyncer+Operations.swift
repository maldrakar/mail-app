import Foundation
import MailModel
import MailProvider
import MailStore

/// Sending the user's changes to the server (0020), and resolving moved messages in their
/// target mailbox.
///
/// ## When
/// The queue of an account is sent before each pass, and between passes as soon as an action
/// is recorded through the engine (``AccountSyncer/sendSoon()``), once a pass resolved a move
/// that has a step left, and when the check of the queue
/// (``SyncPolicy/pendingOperationCheckInterval``) finds actions recorded by another process.
/// Between passes this happens only after a successful pass; while the account waits to retry a
/// failed pass, or for the user, the next pass sends first. An engine that stops after one pass
/// may look at the queue and the outbox once more
/// (``AccountSyncer/sendWhatWasRecordedSinceLastRun()``). An
/// account the engine does not sync may have a task that only sends, with the same check
/// (``SyncEngine/sendWhileRunning(_:since:)``).
///
/// ## Order
/// Operations are sent in the queue's order: one at a time, or consecutive operations that do the
/// same thing in one mailbox together, in one request, each with its own outcome (see
/// `AccountSyncer+Batches.swift`). An operation whose message's UID is
/// not known (it waits behind a move not yet resolved), and every later operation on the same
/// message, wait; the operations on other messages go on, since nothing on the server ties two
/// messages together. One account's queue never waits for another's: each account syncs in its
/// own task.
///
/// ## Failures (0020)
/// - A failure that may pass (a dropped connection, a timeout) stops the run and keeps the
///   operation; the run is tried again after the usual backoff (``SyncPolicy/retryDelay(attempt:random:)``,
///   ``AccountSyncer/operationRetryAt``) or with the next pass, whichever comes first.
/// - A failure that needs the user (a rejected password) keeps the operation and holds the
///   account as a pass does; nothing is sent until the user acts.
/// - Any other failure drops the operation through the store, which undoes it (with every later
///   operation on the same message, newest first), reports it and asks for a targeted re-fetch:
///   a refusal (`permanent`, `unsupported`, which includes OVERQUOTA) as
///   ``MailStore/UndoReason/refused``; a mailbox not found as
///   ``MailStore/UndoReason/targetMailboxGone`` when the error names a move's target, otherwise
///   ``MailStore/UndoReason/mailboxGone``; a new validity as
///   ``MailStore/UndoReason/mailboxReset``; a message not found as
///   ``MailStore/UndoReason/messageGone``; anything else as ``MailStore/UndoReason/failed``.
///   Over quota is a refusal rather than something that waits for the user: the queue would
///   otherwise hold the message's later actions, and the local state would differ from the
///   server's, for as long as the mailbox stays full, while the report tells the user at once.
///
/// ## Flags and removals
/// A flag operation is sent as one addition or one removal of its flag, never as a whole set,
/// and always with the user's last action, even when it matches what the server last reported.
/// A server ignores a flag change for a message that no longer exists, so the message is looked
/// for after the change: when it was deleted elsewhere, the operation is dropped as
/// ``MailStore/UndoReason/messageGone`` (its row deleted, the action reported) rather than taken
/// as sent. A removal of a message already gone is done: it is what the user asked for.
/// A removal for good removes only the chosen message. A server that cannot remove chosen
/// messages only marks it deleted (0020's consequences): the operation is then done, and the
/// message stays on the server, marked, until a client expunges the mailbox.
///
/// ## Moves
/// Each step of a move is saved in the operation's progress (``MoveProgress``) before the next
/// is taken, so a crash or a lost answer at any point resumes without loss:
/// 1. The target's next UID is read and saved with its validity: the bound above which a copy
///    of the message cannot be an older message (0020's proof). The step is `sent`.
/// 2. The move is sent: in one step (MOVE), or as a copy (a server without MOVE). When the
///    server names the new UID, a move in one step is done; a copy is `copied` and goes on with
///    step 3. Otherwise (no UIDPLUS, or a lost answer: the step stays `sent` and the next run
///    looks at the source first), the source decides: a message still in the source after a
///    move in one step was not moved (RFC 6851), and is moved again from step 1, with a new
///    bound (a message that came into the target since the first one cannot be the moved
///    message); a message gone from it, or one copied without a named UID, is `awaiting` the
///    target's sync.
/// 3. A copied message is removed from the source (only that UID), and the move is done. After
///    an interruption the target's validity is read first: a copy proven at another validity
///    proves nothing, and the move is dropped as ``MailStore/UndoReason/mailboxReset`` with the
///    source left alone. When the removal fails for good, the move is done all the same (the
///    copy is what the user asked for) and the original is fetched again in the source, where
///    it stays; a server that can only mark it deleted did what a removal does there.
///
/// The target's sync resolves an `awaiting` move: it fetches the target's messages from the
/// saved bound on, and takes the first (lowest UID) whose Message-ID matches the moved message.
/// Every sync of the target also matches the messages it stores this way against moves that are
/// `sent`, so the server's copy of a moved message is never stored as a second row. A match
/// below the bound is never taken: one mailbox often holds two copies with one Message-ID. A
/// message without a Message-ID matches on its subject, date and size instead (no match at all
/// when it has neither subject nor date). A match completes an `awaiting` move in one step, and
/// makes a copy `copied`; the copy is then held back from the store (not a row of its own: it
/// becomes the moved row once the source is removed), in this sync and every later one until
/// then. A match of a move in one step still `sent` proves nothing (the move may not have
/// happened, and the match be another message): it is held back too (only the first match; a
/// later one, in a later sync, is a message of its own), and the source decides;
/// when the source still holds the message, the held-back message is fetched again as a message
/// of its own. A message held back either way is saved with the move (``MoveProgress/held``),
/// and fetched again when the move is dropped, by the sender or by the store within a pass (a
/// source reset or gone, a refusal), so that it is never left on the server without a row.
/// With no match: a copy whose source still held the message is sent again from
/// step 1, once (a duplicate is acceptable, a loss is not); a second miss, or a moved message
/// that cannot be matched at all, drops the move as ``MailStore/UndoReason/failed``, leaving the
/// message in its source. A message in neither mailbox is gone, and its operations are dropped
/// as ``MailStore/UndoReason/messageGone``.
extension AccountSyncer {
  /// The steps of sending a move where tests simulate a crash (``operationHook``).
  enum OperationStep: Hashable, Sendable {
    /// The progress `sent` is saved, before the move or copy is sent.
    case progressSaved
    /// The server answered the move or copy, before the answer is recorded.
    case answered
    /// The progress `copied` is saved, before the source is removed.
    case copyRecorded
    /// The copied source is removed, before the move is recorded as done.
    case sourceRemoved
  }

  /// What the sending side records about a move between its steps (the operation's progress).
  struct MoveProgress: Codable, Hashable, Sendable {
    /// How the move is sent.
    enum Mode: String, Codable, Sendable {
      /// One step on the server (``MailProvider/WriteSupport/Move/singleStep``).
      case single
      /// A copy, then a removal from the source (``MailProvider/WriteSupport/Move/copyThenRemove``).
      case copy
      /// Not a move: the append of a Sent copy (``MailStore/PendingOperation/Kind/append``), with
      /// the same bound and proof (see `AccountSyncer+Outbox.swift`). It has no source; the
      /// local copy stands for it (``inSource`` is always `true`).
      case append
    }

    /// Where the move stands.
    enum Step: String, Codable, Sendable {
      /// The bound is saved and the move or copy may have been sent; its outcome is not known.
      case sent
      /// The server took the move or copy without naming the new UID: the target's sync looks
      /// for the message.
      case awaiting
      /// The copy is proven in the target (``newUID``); the source is still to be removed.
      case copied
      /// The target's sync did not find a copy while the source held the message: the move is
      /// sent again from step 1 (``resends`` counts these).
      case restart
    }

    var mode: Mode
    var step: Step
    /// The target's validity when the bound was read.
    var targetValidity: UInt32
    /// The target's next UID before anything was sent: a copy of the message has a UID at or
    /// above it.
    var targetNext: UInt32
    /// The message's UID in the target, once proven (``Step/copied``).
    var newUID: UInt32?
    /// Whether the source still held the message when it was last looked at
    /// (``Step/awaiting``): with no match in the target, a copy is then sent again rather than
    /// the message taken as gone.
    var inSource: Bool?
    /// How many times the move was sent again from step 1 (``Step/restart``); bounded by
    /// ``AccountSyncer/maxResends``, across restarts of the process.
    var resends: Int?
    /// A message of the target that matched a move in one step while it was ``Step/sent``: held
    /// back from the store until the source decides whether it is the moved message.
    var heldUID: UInt32?

    init(
      mode: Mode, step: Step, targetValidity: UInt32, targetNext: UInt32, newUID: UInt32? = nil,
      inSource: Bool? = nil, resends: Int? = nil
    ) {
      self.mode = mode
      self.step = step
      self.targetValidity = targetValidity
      self.targetNext = targetNext
      self.newUID = newUID
      self.inSource = inSource
      self.resends = resends
    }

    /// The progress saved as `text`; `nil` when there is none, or it cannot be read (the move
    /// is then sent again from its start: at worst a duplicate).
    init?(_ text: String?) {
      guard let data = text?.data(using: .utf8),
        let value = try? JSONDecoder().decode(Self.self, from: data)
      else { return nil }
      self = value
    }

    /// The progress as the store keeps it.
    var text: String {
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The message of the target the move keeps from being stored as a row of its own: the
    /// proven copy (``Step/copied``), or the match held back (``heldUID``). The store keeps it
    /// beside the progress and fetches it again when the move is dropped.
    var held: StoredUID? {
      let uid = step == .copied ? newUID : heldUID
      return uid.map { StoredUID(uid: $0, uidValidity: targetValidity) }
    }

    /// The progress at `step`; ``resends`` and ``heldUID`` are kept.
    func with(step: Step, newUID: UInt32? = nil, inSource: Bool? = nil) -> Self {
      var copy = self
      copy.step = step
      copy.newUID = newUID
      copy.inSource = inSource
      return copy
    }
  }

  /// A move into the mailbox being synchronised that its sync may resolve.
  struct MoveCandidate: Sendable {
    var operation: PendingOperation
    var progress: MoveProgress
    var key: MatchKey

    /// Whether the move, still `sent`, already holds back another message than `uid`: it keeps
    /// that one, the first match (the lowest UID, which its resolution would take too), and a
    /// later match is a message of its own. Holding the later one instead would leave the first
    /// on the server without a row and without a re-fetch when the move is dropped.
    func holdsAnother(_ uid: UInt32) -> Bool {
      guard progress.step == .sent, let held = progress.heldUID else { return false }
      return held != uid
    }
  }

  /// What a message in the target must share with a moved message to be taken for it, above the
  /// saved bound: its Message-ID, or, without one, its subject, date and size.
  struct MatchKey: Hashable, Sendable {
    var messageID: String?
    var subject: String?
    var sentDate: Date?
    var size: Int64?

    /// `nil` when the header says too little to be matched (a minimal header, or a message
    /// with neither Message-ID, subject nor date).
    init?(_ header: MessageHeader) {
      if let messageID = header.messageIDHeader, !messageID.isEmpty {
        self.messageID = messageID
      } else {
        guard header.subject != nil || header.sentDate != nil else { return nil }
        subject = header.subject
        sentDate = header.sentDate
        size = header.size
      }
    }
  }

  /// A failure that may pass while sending: the run stops and is tried again later.
  struct OperationFailure: Error {
    var error: MailProviderError
  }

  /// What sending one operation came to.
  enum SendOutcome {
    /// The operation was completed, dropped or moved on a step: the queue is read again.
    case progressed
    /// It cannot go on now (it waits behind a move, or for the target's sync): the later
    /// operations on its message wait too.
    case waiting
  }

  // MARK: Running the queue

  /// For tests: sets ``operationHook``.
  func setOperationHook(_ hook: (@Sendable (OperationStep) throws -> Void)?) {
    operationHook = hook
  }

  /// For tests: sets ``queueRunHook``.
  func setQueueRunHook(_ hook: (@Sendable () async -> Void)?) {
    queueRunHook = hook
  }

  /// Whether a send is due between passes at `now`.
  func operationsDue(at now: Date) -> Bool {
    operationsRequested && (operationRetryAt.map { now >= $0 } ?? true)
  }

  /// When the loop, waiting after a successful pass, next looks for actions recorded by
  /// another process; `nil` when it does not.
  func queueCheck(after now: Date) -> Date? {
    context.policy.pendingOperationCheckInterval.map { now.addingTimeInterval($0.timeInterval) }
  }

  /// Asks for a send when the queue holds operations it did not hold when the last run ended
  /// (another process recorded or merged actions).
  func checkForNewOperations() async {
    guard let signature = try? await queueSignature() else { return }
    if !signature.isEmpty && signature != lastQueueSignature { operationsRequested = true }
  }

  /// The queue's operations and their revisions, in order.
  func queueSignature() async throws -> [Int64] {
    Self.signature(of: try await database.pendingOperations(of: id))
  }

  /// The operations of `queue` and their revisions, in order.
  static func signature(of queue: [PendingOperation]) -> [Int64] {
    queue.flatMap { [$0.id.rawValue, Int64($0.revision)] }
  }

  /// Sends the queue between passes.
  ///
  /// - Returns: Whether a sign-in failure now holds the account (see ``hold(_:namedSince:)``).
  func sendBetweenPasses() async -> Bool {
    let namedBefore = namedRequests
    do {
      try await sendPendingOperations()
    } catch let failure as AccountFailure {
      await closeSession()
      let issue = SyncIssue(failure.error, reason: failure.reason)
      switch failure.error.kind {
      case .transient, .cancelled:
        backOff(issue)
        await publishOperations()
      default:
        if hold(issue, namedSince: namedBefore) {
          hub.update(id) { status in
            status.activity = .needsAttention(issue)
            status.nextSync = nil
          }
          return true
        }
        // Settings or a server that cannot work now: the next pass reports it. Kept for the
        // status meanwhile (an account that is only sent for has no pass to report it).
        operationsRequested = false
        operationIssue = issue
        await publishOperations()
      }
    } catch {
      // Cancelled: the loop ends.
    }
    return false
  }

  /// Sends the account's queue, in order, until every operation is sent or waits (see the
  /// type's documentation). A failure that may pass ends the run and sets the backoff.
  ///
  /// - Throws: ``AccountFailure`` when no session can be opened, or the server needs the user;
  ///   `CancellationError`; a ``MailStore/SimulatedCrash`` from ``operationHook``.
  func sendPendingOperations() async throws {
    operationsRequested = false
    // The queue as it stands, actions of another process included.
    await publishOperations()
    // The queue as the run last read it, when it found nothing more to send. Reading it again
    // after the run would count an action recorded meanwhile by another process as seen, and
    // the check (``checkForNewOperations()``) would not find it.
    var left: [Int64]?
    // The queue this attempt set out to send.
    let attempted = try? await queueSignature()
    do {
      left = try await sendQueue()
      operationRetryAttempt = 0
      operationRetryAt = nil
      operationIssue = nil
    } catch {
      if Task.isCancelled || error is CancellationError || error is SimulatedCrash {
        await publishOperations()
        throw error
      }
      if error is AccountFailure {
        // No session (the server cannot be reached, or refuses to sign in), or the server needs
        // the user: the queue as this attempt found it counts as tried, so neither the check
        // nor the last look (``sendWhatWasRecordedSinceLastRun()``) signs in again for it. A
        // failure that may pass is tried again after its backoff; a queue that changes (a new
        // action), an update of the account or the next pass tries it once more.
        if let attempted { lastQueueSignature = attempted }
        await publishOperations()
        throw error
      }
      if let failure = error as? OperationFailure {
        if failure.error.sessionEnded { await closeSession() }
        backOff(SyncIssue(failure.error))
      } else {
        // The local store failed.
        let local: SyncIssue.LocalFailure =
          StorageFailure.isBusy(error)
          ? .busy : StorageFailure.isOutOfSpace(error) ? .outOfSpace : .failed
        backOff(
          SyncIssue(
            kind: .transient, detail: "the local store failed: \(error)", localFailure: local))
      }
    }
    await queueRunHook?()
    await collectSettledCopies()
    // After a failure, the send is asked for again anyway (see `backOff(_:)`).
    if let left {
      lastQueueSignature = left
    } else {
      lastQueueSignature = try? await queueSignature()
    }
    await publishOperations()
    // Appends of Sent copies change what is kept on this device.
    await publishOutbox()
  }

  /// Sends the queue once outside the loop, on a session of its own that is closed after (see
  /// ``SyncEngine/sendPendingOperationsNow(of:)``); while the loop runs, only asks it to send.
  ///
  /// - Parameter lastLook: Whether this is the last look
  ///   (``sendWhatWasRecordedSinceLastRun()``): the outbox sends only the messages asked for
  ///   since, and the queue is sent only when it holds operations the last run did not leave in
  ///   it (a Sent copy of a message just sent, or actions another process recorded).
  func sendOutsideLoop(lastLook: Bool = false) async -> SyncEngine.ImmediateSend {
    guard !isRunning else {
      sendNow()
      return .requested
    }
    // Not waited for: this send is asked for now.
    operationRetryAttempt = 0
    operationRetryAt = nil
    do {
      try await sendOutbox(askedForOnly: lastLook)
      // Read after the outbox, which may have queued a Sent copy's append.
      let sendingQueue = lastLook ? await queueChangedSinceLastRun() : true
      if sendingQueue { try await sendPendingOperations() }
      await collectSettledCopies()
    } catch let failure as AccountFailure {
      operationIssue = SyncIssue(failure.error, reason: failure.reason)
      await publishOperations()
    } catch {
      operationIssue = SyncIssue(
        MailProviderError(.cancelled, "sending was stopped: \(error)", sessionEnded: true))
      await publishOperations()
    }
    await closeSession()
    return .attempted(operationIssue)
  }

  /// The last look, once the account's task has stopped (see
  /// ``SyncEngine/stop(sendingLeftOperations:)``): sends once, outside the loop, what another
  /// process recorded and left to this one since the last run: the messages of the outbox
  /// asked to go now (``isAskedFor(_:)``: queued, or sent again by the user), oldest first,
  /// under every rule of the outbox's run, and the queue when it holds operations the last run
  /// did not leave in it (actions, and the Sent copies of the messages this look sent). One run
  /// of each, never a loop. Not touched: a message waiting for its retry time (the last run's
  /// failures among them, even once their time has come), one that may have been sent, an
  /// attempt left in flight; a queue the last attempt left as it is, whether it sent or failed
  /// (an operation waiting for a server that does not answer or cannot be reached, or for a
  /// move's turn); and an account held for the user (a rejected password, for its sending or
  /// its sync): no sign-in that would fail again. With nothing new, it costs two reads of the
  /// store.
  func sendWhatWasRecordedSinceLastRun() async {
    guard !isRunning, heldIssue == nil, !Task.isCancelled else { return }
    var due = await outboxHoldsMessagesAskedFor()
    if !due { due = await queueChangedSinceLastRun() }
    guard due else { return }
    _ = await sendOutsideLoop(lastLook: true)
  }

  /// Whether the queue holds operations the last run did not leave in it.
  func queueChangedSinceLastRun() async -> Bool {
    guard let signature = try? await queueSignature() else { return false }
    return !signature.isEmpty && signature != lastQueueSignature
  }

  /// The queue as this process last knew it (``lastQueueSignature``), before a task that only
  /// sends starts (``SyncEngine/sendWhileRunning(_:since:)``): what was recorded after it is
  /// sent by the task's check.
  func setLastQueueSignature(_ signature: [Int64]) {
    lastQueueSignature = signature
  }

  /// Keeps the queue for another attempt after the usual backoff.
  private func backOff(_ issue: SyncIssue) {
    operationRetryAttempt += 1
    let delay = context.policy.retryDelay(attempt: operationRetryAttempt, random: context.random())
    operationRetryAt = context.clock.now.addingTimeInterval(delay)
    operationsRequested = true
    operationIssue = issue
  }

  /// Publishes the size of the queue and why sending waits.
  func publishOperations() async {
    let count = try? await database.pendingOperations(of: id).count
    let issue = operationIssue
    let next = issue == nil ? nil : operationRetryAt
    hub.update(id) { status in
      if let count { status.operations.pendingCount = count }
      status.operations.issue = issue
      status.operations.nextAttempt = next
    }
  }

  /// - Returns: The signature (``signature(of:)``) of the queue as it last read it, when it
  ///   found nothing more to send.
  private func sendQueue() async throws -> [Int64] {
    var waiting = Set<MessageID>()
    // Each operation in each state is sent at most once per run, whatever happens.
    var sent = Set<[Int64]>()
    // Operations whose batch failed without saying which of them failed: sent one by one.
    var oneByOne = Set<PendingOperationID>()
    var mailboxes: [MailboxID: Mailbox]?
    func state(_ operation: PendingOperation) -> [Int64] {
      [
        operation.id.rawValue, Int64(operation.revision),
        Int64(operation.progress?.hashValue ?? 0),
      ]
    }
    while true {
      try Task.checkCancellation()
      // A message's earliest operation comes first in the queue.
      let queue = try await database.pendingOperations(of: id)
      let ready = queue.filter { !waiting.contains($0.messageID) }
      guard let operation = ready.first else { return Self.signature(of: queue) }
      guard sent.insert(state(operation)).inserted else {
        waiting.insert(operation.messageID)
        continue
      }
      if mailboxes == nil {
        mailboxes = Dictionary(
          try await database.mailboxes(of: id).map { ($0.id, $0.mailbox) },
          uniquingKeysWith: { first, _ in first })
      }
      // The operations right behind it that go in the same request (see `Batches`): each is
      // its message's earliest, since the batch starts at the earliest ready operation and
      // takes no message twice.
      var batch = [operation]
      var keys = Set<MatchKey>()
      if !oneByOne.contains(operation.id), try await takesMatchKey(operation, into: &keys) {
        var messages: Set = [operation.messageID]
        for next in ready.dropFirst() {
          guard batch.count < Self.maxBatchSize, Self.batchable(operation, next),
            !oneByOne.contains(next.id), !sent.contains(state(next)),
            !messages.contains(next.messageID), try await takesMatchKey(next, into: &keys)
          else { break }
          messages.insert(next.messageID)
          batch.append(next)
        }
      }
      if batch.count == 1 {
        if try await send(operation, mailboxes ?? [:]) == .waiting {
          waiting.insert(operation.messageID)
        }
        continue
      }
      for next in batch.dropFirst() { sent.insert(state(next)) }
      let outcome = try await sendBatch(batch, mailboxes ?? [:])
      waiting.formUnion(outcome.waiting)
      for operation in outcome.oneByOne {
        sent.remove(state(operation))
        oneByOne.insert(operation.id)
      }
    }
  }

  // MARK: One operation

  private func send(_ operation: PendingOperation, _ mailboxes: [MailboxID: Mailbox])
    async throws -> SendOutcome
  {
    // A Sent copy's append has no UID until the server holds the copy.
    if case .append = operation.kind {
      guard let sent = mailboxes[operation.mailboxID] else { return .waiting }
      return try await sendAppend(operation, to: sent)
    }
    // Without a UID it waits behind the move that put the message there.
    guard let uid = operation.uid, let source = mailboxes[operation.mailboxID] else {
      return .waiting
    }
    let validity = MailboxValidity(uidValidity: uid.uidValidity)
    let uids = MessageUIDSet(uids: [uid.uid])
    switch operation.kind {
    case .append:
      // Has no UID until proven: sent above.
      return .waiting

    case .setFlag(let flag, let value, _):
      // An addition or a removal of the one flag, as the user last set it.
      let edit = value ? FlagEdit(addFlags: flag) : FlagEdit(removeFlags: flag)
      do {
        try await usableSession().changeFlags(
          in: source.path, validity: validity, uids: uids, edit)
      } catch let error as MailProviderError {
        return try await fail(operation, error, target: nil)
      }
      // A change to a message that no longer exists does nothing and fails nothing: only a look
      // tells it was deleted elsewhere, which is reported (0020) rather than taken as sent.
      let present: Bool
      do {
        present = try await sourceHolds(uid, source)
      } catch let error as MailProviderError {
        return try await fail(operation, error, target: nil)
      }
      guard present else {
        try await database.dropOperation(operation.id, reason: .messageGone)
        return .progressed
      }
      try await database.completeOperation(operation.id, revision: operation.revision)
      return .progressed

    case .remove:
      // A message already gone is as the user wanted: the removal is done.
      do {
        try await usableSession().removeMessages(in: source.path, validity: validity, uids: uids)
      } catch let error as MailProviderError where error.kind == .unsupported {
        // The server cannot remove chosen messages only: the message is marked deleted and
        // stays so (0020), which is as far as the removal goes there.
        if error.sessionEnded { await closeSession() }
      } catch let error as MailProviderError {
        return try await fail(operation, error, target: nil)
      }
      try await database.completeOperation(operation.id, revision: operation.revision)
      return .progressed

    case .move(let targetID):
      guard let target = mailboxes[targetID] else { return .waiting }
      return try await sendMove(operation, uid, from: source, to: target)
    }
  }

  /// Drops `operation` for a failure that will not pass (see the type's documentation), or
  /// throws for one that may pass or needs the user.
  func fail(
    _ operation: PendingOperation, _ error: MailProviderError, target: Mailbox?
  ) async throws -> SendOutcome {
    if Task.isCancelled { throw CancellationError() }
    if error.sessionEnded { await closeSession() }
    let reason: UndoReason
    switch error.kind {
    case .transient, .cancelled:
      throw OperationFailure(error: error)
    case .authenticationRejected, .credentialsMissing, .secureConnectionFailed:
      throw AccountFailure(error: error)
    case .mailboxNotFound:
      if let target {
        guard let named = error.mailbox else {
          // Which of the two is gone is not said: the next pass's listing settles it.
          throw OperationFailure(error: error)
        }
        reason = Self.samePath(named, target.path) ? .targetMailboxGone : .mailboxGone
      } else {
        reason = .mailboxGone
      }
    case .mailboxReset:
      reason = .mailboxReset
    case .messageNotFound:
      reason = .messageGone
    case .permanent, .unsupported:
      reason = .refused
    case .invalidRequest:
      context.reportBug("the engine sent a change the provider refused: \(SyncIssue(error))")
      reason = .failed
    case .messageTooLarge:
      reason = .failed
    }
    try await database.dropOperation(operation.id, reason: reason)
    return .progressed
  }

  static func samePath(_ first: String, _ second: String) -> Bool {
    first == second || (first.uppercased() == "INBOX" && second.uppercased() == "INBOX")
  }

  // MARK: Moves

  private func sendMove(
    _ operation: PendingOperation, _ uid: StoredUID, from source: Mailbox, to target: Mailbox
  ) async throws -> SendOutcome {
    guard let progress = MoveProgress(operation.progress) else {
      return try await startMove(operation, uid, from: source, to: target)
    }
    switch progress.step {
    case .sent:
      // Sent before, without an answer (a lost answer, or a crash): the source decides.
      let inSource: Bool
      do {
        inSource = try await sourceHolds(uid, source)
      } catch let error as MailProviderError where error.kind == .mailboxNotFound {
        // The source is gone: the message is in the target, or nowhere.
        if error.sessionEnded { await closeSession() }
        inSource = false
      } catch let error as MailProviderError {
        return try await fail(operation, error, target: nil)
      }
      if progress.mode == .single && inSource {
        // Not moved (RFC 6851). A message of the target held back as its match is another
        // message: fetched again. The move is sent again from step 1, with a new bound: a
        // message that came into the target meanwhile (that one included) is below it, so it
        // cannot be taken for the moved message when the server does not name the new UID.
        if let held = progress.held {
          try await database.requestRefetch(held, in: target.id)
        }
        return try await startMove(
          operation, uid, from: source, to: target, resends: progress.resends)
      }
      try await save(progress.with(step: .awaiting, inSource: inSource), of: operation)
      return .waiting
    case .awaiting:
      return .waiting
    case .copied:
      return try await resumeRemoval(operation, uid, from: source, to: target, progress)
    case .restart:
      return try await startMove(
        operation, uid, from: source, to: target, resends: progress.resends)
    }
  }

  /// Step 1: saves the bound, then sends.
  private func startMove(
    _ operation: PendingOperation, _ uid: StoredUID, from source: Mailbox, to target: Mailbox,
    resends: Int? = nil
  ) async throws -> SendOutcome {
    let session = try await usableSession()
    let bound: (validity: UInt32, next: UInt32)
    do {
      bound = try await targetBound(target, session)
    } catch let error as MailProviderError where error.kind == .mailboxNotFound {
      if error.sessionEnded { await closeSession() }
      try await database.dropOperation(operation.id, reason: .targetMailboxGone)
      return .progressed
    } catch let error as MailProviderError {
      return try await fail(operation, error, target: nil)
    }
    let progress = MoveProgress(
      mode: session.writeSupport.move == .singleStep ? .single : .copy, step: .sent,
      targetValidity: bound.validity, targetNext: bound.next, resends: resends)
    guard try await save(progress, of: operation) else { return .progressed }
    try operationHook?(.progressSaved)
    return try await perform(operation, uid, from: source, to: target, progress)
  }

  /// Step 2: the move or the copy.
  private func perform(
    _ operation: PendingOperation, _ uid: StoredUID, from source: Mailbox, to target: Mailbox,
    _ progress: MoveProgress
  ) async throws -> SendOutcome {
    let validity = MailboxValidity(uidValidity: uid.uidValidity)
    let uids = MessageUIDSet(uids: [uid.uid])
    switch progress.mode {
    case .single:
      let result: MoveResult
      do {
        result = try await usableSession().moveMessages(
          in: source.path, validity: validity, uids: uids, to: target.path)
      } catch let error as MailProviderError {
        return try await fail(operation, error, target: target)
      }
      try operationHook?(.answered)
      if let newUID = Self.newUID(of: uid, in: result.newUIDs) {
        return try await complete(operation, newUID)
      }
      guard result.sources == .removed else {
        // Not the contract of a move in one step: looked at again as after a lost answer.
        return .waiting
      }
      // Gone from the source, moved or never there: the target's sync finds it, or not.
      try await save(progress.with(step: .awaiting, inSource: false), of: operation)
      return .waiting

    case .copy:
      let newUIDs: NewUIDs
      do {
        newUIDs = try await usableSession().copyMessages(
          in: source.path, validity: validity, uids: uids, to: target.path)
      } catch let error as MailProviderError {
        return try await fail(operation, error, target: target)
      }
      try operationHook?(.answered)
      if let newUID = Self.newUID(of: uid, in: newUIDs) {
        var copied = progress.with(step: .copied, newUID: newUID.uid)
        copied.targetValidity = newUID.uidValidity
        guard try await save(copied, of: operation) else { return .progressed }
        try operationHook?(.copyRecorded)
        return try await removeSource(operation, uid, from: source, copied)
      }
      // Copied without a named UID, or not at all (a UID missing from the map may still be in
      // the source): the target's sync looks for it.
      let inSource: Bool
      do {
        inSource = try await sourceHolds(uid, source)
      } catch let error as MailProviderError where error.kind == .mailboxNotFound {
        if error.sessionEnded { await closeSession() }
        inSource = false
      } catch let error as MailProviderError {
        return try await fail(operation, error, target: nil)
      }
      try await save(progress.with(step: .awaiting, inSource: inSource), of: operation)
      return .waiting

    case .append:
      // Not a move (see `sendAppend`).
      return .waiting
    }
  }

  /// Step 3 after an interruption: the copy is proven only at the validity it was proven at.
  private func resumeRemoval(
    _ operation: PendingOperation, _ uid: StoredUID, from source: Mailbox, to target: Mailbox,
    _ progress: MoveProgress
  ) async throws -> SendOutcome {
    let validity: UInt32?
    do {
      validity = try await usableSession().status(of: target.path).validity.uidValidity
    } catch let error as MailProviderError where error.kind == .mailboxNotFound {
      // The copy went with the target; the source still holds the message.
      if error.sessionEnded { await closeSession() }
      try await database.dropOperation(operation.id, reason: .targetMailboxGone)
      return .progressed
    } catch let error as MailProviderError {
      return try await fail(operation, error, target: nil)
    }
    guard validity == progress.targetValidity else {
      // The target was rebuilt: the copy's UID names nothing any more, and storing it would
      // show another message under the moved one. The source keeps the message.
      try await database.dropOperation(operation.id, reason: .mailboxReset)
      return .progressed
    }
    return try await removeSource(operation, uid, from: source, progress)
  }

  /// A move whose copy is proven in the target, with the message's UID in the source.
  struct ProvenCopy {
    var operation: PendingOperation
    var uid: StoredUID
    var progress: MoveProgress
  }

  /// Step 3: removes a copied message from the source, then records the move as done.
  func removeSource(
    _ operation: PendingOperation, _ uid: StoredUID, from source: Mailbox,
    _ progress: MoveProgress
  ) async throws -> SendOutcome {
    let waiting = try await removeSources(
      [ProvenCopy(operation: operation, uid: uid, progress: progress)], from: source)
    return waiting.isEmpty ? .progressed : .waiting
  }

  /// Step 3 for copied messages of one source at one validity: removes them from the source in
  /// one request (only their UIDs), then records each move as done.
  ///
  /// - Returns: The messages whose move waits (see ``complete(_:_:)``).
  func removeSources(_ copies: [ProvenCopy], from source: Mailbox) async throws -> Set<MessageID> {
    var proven: [(copy: ProvenCopy, newUID: UInt32)] = []
    for copy in copies {
      guard let newUID = copy.progress.newUID else {
        // Unreadable progress: sent again from the start.
        try await database.setProgress(nil, of: copy.operation.id)
        continue
      }
      proven.append((copy, newUID))
    }
    guard let first = proven.first else { return [] }
    do {
      try await usableSession().removeMessages(
        in: source.path, validity: MailboxValidity(uidValidity: first.copy.uid.uidValidity),
        uids: MessageUIDSet(uids: proven.map(\.copy.uid.uid)))
    } catch let error as MailProviderError {
      switch error.kind {
      case .transient, .cancelled, .authenticationRejected, .credentialsMissing,
        .secureConnectionFailed:
        // Thrown: the moves stay `copied`.
        _ = try await fail(first.copy.operation, error, target: nil)
        return []
      default:
        // The copy is proven in the target, which is what the user asked for: the move is done.
        if error.sessionEnded { await closeSession() }
        if error.kind != .unsupported {
          // The original may still be in the source (a refusal; a source gone or rebuilt has
          // nothing left under the UID): fetched again, it is shown there as well. A server
          // that can only mark it deleted did what a removal does there, as for a removal for
          // good (see `docs/known-limitations.md`).
          for (copy, _) in proven { try await database.requestRefetch(copy.uid, in: source.id) }
        }
      }
    }
    try operationHook?(.sourceRemoved)
    var waiting = Set<MessageID>()
    for (copy, newUID) in proven {
      let done = try await complete(
        copy.operation, StoredUID(uid: newUID, uidValidity: copy.progress.targetValidity))
      if done == .waiting { waiting.insert(copy.operation.messageID) }
    }
    return waiting
  }

  func complete(_ operation: PendingOperation, _ newUID: StoredUID) async throws
    -> SendOutcome
  {
    do {
      try await database.completeOperation(
        operation.id, revision: operation.revision, newUID: newUID)
    } catch MailStoreError.uidInUse {
      // The store's known gap: another row with actions of its own holds the UID. The move
      // stays queued until one of them is settled.
      return .waiting
    }
    return .progressed
  }

  /// Saves the progress, with the message of the target it holds back (``MoveProgress/held``).
  ///
  /// - Returns: Whether the operation is still queued.
  @discardableResult
  func save(_ progress: MoveProgress, of operation: PendingOperation) async throws
    -> Bool
  {
    try await database.setProgress(progress.text, holding: progress.held, of: operation.id)
  }

  /// The message's UID in the target, when the server named it.
  static func newUID(of uid: StoredUID, in newUIDs: NewUIDs) -> StoredUID? {
    guard case .reported(let validity, let map) = newUIDs, let new = map[uid.uid],
      let targetValidity = validity.uidValidity
    else { return nil }
    return StoredUID(uid: new, uidValidity: targetValidity)
  }

  /// The target's validity and next UID, read before anything is sent.
  func targetBound(_ target: Mailbox, _ session: any MailProviderSession) async throws
    -> (validity: UInt32, next: UInt32)
  {
    let status = try await session.status(of: target.path)
    guard let validity = status.validity.uidValidity else {
      throw MailProviderError(
        .unsupported, "the server's validity for \(target.path) does not fit the store",
        sessionEnded: false)
    }
    if let next = status.nextUID { return (validity, next) }
    let highest = try await session.messageUIDs(in: target.path, validity: status.validity).max
    return (validity, highest.map { $0 == UInt32.max ? $0 : $0 + 1 } ?? 1)
  }

  /// Whether the source still holds the message (a fetch of its UID with minimal detail).
  private func sourceHolds(_ uid: StoredUID, _ source: Mailbox) async throws -> Bool {
    let session = try await usableSession()
    do {
      return try await session.fetchHeaders(
        in: source.path, validity: MailboxValidity(uidValidity: uid.uidValidity),
        uids: MessageUIDSet(uids: [uid.uid]),
        options: HeaderFetchOptions(order: .ascending, batchSize: 1, detail: .minimal)
      ) { stream in
        var found = false
        // Read to the end: leaving a stream early ends the session.
        for try await batch in stream where batch.contains(where: { $0.uid == uid.uid }) {
          found = true
        }
        return found
      }
    } catch let error as MailProviderError where error.kind == .messageTooLarge {
      // Unreadable, but there.
      if error.sessionEnded { await closeSession() }
      return true
    }
  }

  // MARK: Resolving moves in the target's sync

  /// How many times a move by copy is sent again from step 1 when the target's sync does not
  /// find the copy while the source holds the message.
  static let maxResends = 1

  /// Before a sync of `mailbox` at `validity` (the stored messages being at `storedValidity`):
  /// - holds back the proven copies of moves still to remove their source (``heldBack``), and
  ///   deletes a row of their own that an earlier sync stored for one, when that row has no
  ///   actions of its own (checked by the store in the deletion's transaction, so an action
  ///   recorded meanwhile keeps the row), so that each is shown once, as the moved row;
  /// - settles the moves `awaiting` its sync whose bound belongs to another validity (the
  ///   target was rebuilt since), or that cannot be matched (see `giveUp`);
  /// - keeps the others the sync may resolve (``moveCandidates``).
  func prepareMoveResolution(into mailbox: Mailbox, validity: UInt32, storedValidity: UInt32?)
    async throws
  {
    var candidates: [MoveCandidate] = []
    for operation in try await database.pendingOperations(of: id) {
      let into: MailboxID
      switch operation.kind {
      case .move(let target): into = target
      case .append: into = operation.mailboxID
      case .setFlag, .remove: continue
      }
      guard into == mailbox.id, var progress = MoveProgress(operation.progress),
        progress.step != .restart
      else { continue }
      if progress.mode == .append && progress.targetValidity != validity {
        // Sent was rebuilt while the append's outcome was not known: a copy it made, if any, is
        // somewhere in the mailbox now, so the whole mailbox is the bound. Never appended again
        // unseen.
        progress.targetValidity = validity
        progress.targetNext = 1
        if progress.step == .sent { progress.step = .awaiting }
        try await save(progress, of: operation)
      }
      if progress.step == .copied {
        // At another validity the sender drops the move (see `resumeRemoval`).
        guard progress.targetValidity == validity, let newUID = progress.newUID else { continue }
        heldBack[mailbox.id, default: []].insert(newUID)
        if storedValidity == validity {
          try await database.removeMessageWithoutOperations(
            StoredUID(uid: newUID, uidValidity: validity), in: mailbox.id)
        }
        continue
      }
      if progress.targetValidity != validity {
        // A `sent` move goes through the sender's look at its source first.
        if progress.step == .awaiting { try await giveUp(operation, progress, .mailboxReset) }
        continue
      }
      guard let header = try await database.storedHeader(of: operation.messageID),
        let key = MatchKey(header)
      else {
        // Nothing to match it by: sending it again would not help.
        if progress.step == .awaiting {
          try await giveUp(operation, progress, .messageGone, matchable: false)
        }
        continue
      }
      candidates.append(MoveCandidate(operation: operation, progress: progress, key: key))
    }
    moveCandidates[mailbox.id] = candidates
  }

  /// Looks in the target for the messages of moves `awaiting` its sync: fetches its messages
  /// from the lowest saved bound on (ignoring the new-mail floor), which ``resolveMoves(in:into:)``
  /// matches as they are stored; then settles the moves still without a match.
  ///
  /// - Returns: Whether it fetched anything.
  func lookUpAwaitingMoves(
    in mailbox: Mailbox, validity: MailboxValidity, state: MailboxSyncState
  ) async throws -> Bool {
    let awaiting = (moveCandidates[mailbox.id] ?? []).filter { $0.progress.step == .awaiting }
    guard let lowest = awaiting.map(\.progress.targetNext).min() else { return false }
    try await fetchAndStore(
      MessageUIDSet([lowest...UInt32.max]), order: .ascending, in: mailbox, validity: validity,
      state: state)
    let resolved = Set(awaiting.map(\.operation.id)).subtracting(
      (moveCandidates[mailbox.id] ?? []).map(\.operation.id))
    for candidate in awaiting where !resolved.contains(candidate.operation.id) {
      try await giveUp(candidate.operation, candidate.progress, .messageGone)
    }
    moveCandidates[mailbox.id]?.removeAll { $0.progress.step == .awaiting }
    return true
  }

  /// A move `awaiting` the target's sync that cannot be resolved there.
  ///
  /// - When the source held the message, a copy is sent again from step 1, at most
  ///   ``maxResends`` times (the count is saved with the progress, so it survives a restart):
  ///   a duplicate is acceptable, a loss is not. After that, or at once when the moved message
  ///   cannot be matched at all (`matchable` false: sending again would not help), the move is
  ///   dropped as ``MailStore/UndoReason/failed``: undone and reported, the message back in its
  ///   source, which is left alone. A copy the server made stays in the target as a message of
  ///   its own.
  /// - Otherwise the message is in neither mailbox (or cannot be told apart), and its
  ///   operations are dropped for `reason`.
  private func giveUp(
    _ operation: PendingOperation, _ progress: MoveProgress, _ reason: UndoReason,
    matchable: Bool = true
  ) async throws {
    guard progress.inSource == true else {
      try await database.dropOperation(operation.id, reason: reason)
      return
    }
    let resends = progress.resends ?? 0
    guard matchable && resends < Self.maxResends else {
      try await database.dropOperation(operation.id, reason: .failed)
      return
    }
    var again = progress.with(step: .restart)
    again.resends = resends + 1
    try await save(again, of: operation)
    operationsRequested = true
  }

  /// Matches a batch the sync of `mailbox` is about to store against the moves into it (see the
  /// type's documentation), and returns what is left to store.
  func resolveMoves(in batch: [MessageHeader], into mailbox: Mailbox) async throws
    -> [MessageHeader]
  {
    let held = heldBack[mailbox.id] ?? []
    guard var candidates = moveCandidates[mailbox.id], !candidates.isEmpty || !held.isEmpty
    else { return batch }
    var kept: [MessageHeader] = []
    for header in batch.sorted(by: { $0.uid < $1.uid }) where !held.contains(header.uid) {
      guard let key = MatchKey(header),
        let index = candidates.firstIndex(where: {
          $0.key == key && header.uid >= $0.progress.targetNext && !$0.holdsAnother(header.uid)
        })
      else {
        kept.append(header)
        continue
      }
      let candidate = candidates.remove(at: index)
      let operation = candidate.operation
      switch (candidate.progress.mode, candidate.progress.step) {
      case (.append, _):
        // The Sent copy, above the bound read before the append: the local copy takes its UID.
        if try await complete(
          operation,
          StoredUID(uid: header.uid, uidValidity: candidate.progress.targetValidity))
          == .progressed
        {
          appendsSettled = true
        }
        kept.append(header)
        operationsRequested = true
      case (.single, .sent):
        // The move's outcome is not known, so this may be another message: the source decides
        // (0020). Until then the message is held back; it is fetched again either way (from
        // the bound when the source no longer holds the moved message, by UID otherwise).
        if candidate.progress.heldUID == nil {
          var progress = candidate.progress
          progress.heldUID = header.uid
          try await save(progress, of: operation)
        }
        heldBack[mailbox.id, default: []].insert(header.uid)
        operationsRequested = true
      case (.single, _):
        _ = try await complete(
          operation,
          StoredUID(uid: header.uid, uidValidity: candidate.progress.targetValidity))
        // Stored on the moved row, which now has this UID.
        kept.append(header)
        // The operations that waited behind the move have its UID now.
        operationsRequested = true
      case (.copy, _):
        try await save(candidate.progress.with(step: .copied, newUID: header.uid), of: operation)
        // The source is still to be removed; the message becomes the moved row then. Until
        // then it is not stored, whatever later fetches of this sync deliver.
        heldBack[mailbox.id, default: []].insert(header.uid)
        operationsRequested = true
      }
    }
    moveCandidates[mailbox.id] = candidates
    return kept
  }

  // MARK: Re-fetches

  /// Fetches again what dropped operations asked for in `mailbox` (0020), ignoring the
  /// unchanged-mailbox shortcut and the new-mail floor: the UIDs at the current validity, and
  /// for a request of the whole mailbox every message not stored. A UID that no longer exists is
  /// not delivered, and a row still stored under it is removed. Requests for another validity
  /// are discarded (the reset's full fetch covers them).
  ///
  /// - Returns: Whether there was any request.
  func serveRefetchRequests(
    in mailbox: Mailbox, validity: MailboxValidity, state: MailboxSyncState
  ) async throws -> Bool {
    let requests = try await database.refetchRequests(of: id).filter {
      $0.mailboxID == mailbox.id
    }
    guard !requests.isEmpty else { return false }
    var wanted = MessageUIDSet()
    if requests.contains(where: { $0.uid == nil }) {
      let all = try await usableSession().messageUIDs(in: mailbox.path, validity: validity)
      wanted = all.subtracting(MessageUIDSet(try await database.storedUIDRanges(in: mailbox.id)))
    }
    var named = MessageUIDSet()
    for request in requests {
      if let uid = request.uid, uid.uidValidity == validity.uidValidity { named.insert(uid.uid) }
    }
    wanted = wanted.union(named)
    let fetched = try await fetchAndStore(
      wanted, order: .ascending, in: mailbox, validity: validity, state: state)
    // A UID asked for that the whole fetch did not deliver no longer exists. A row still stored
    // under it (a move undone back to the UID it had in its source, which the server moved
    // away) is removed as a message gone: its operations are settled and reported.
    let gone = named.subtracting(fetched)
    if !gone.isEmpty {
      try await database.removeMessages(uids: Array(gone.ascending), in: mailbox.id)
    }
    try await database.removeRefetchRequests(requests)
    return true
  }
}
