import Foundation
import MailModel
import MailProvider
import MailStore

/// Batches: consecutive operations of the queue that do the same thing in one mailbox go to the
/// server in one request (0020 leaves the shape of the requests open).
///
/// A batch starts at the earliest operation that is ready to go and takes the ready operations
/// right behind it, in the queue's order, while each acts in the same mailbox at the same
/// validity with a known UID, does the same thing (the same flag set to the same value; a
/// removal for good; a move to the same mailbox that has not started yet, of a message whose
/// match key no other move of the batch shares: see ``AccountSyncer/takesMatchKey(_:into:)``),
/// is on a message not already in the batch, and was not sent in this state in this run; at most
/// ``AccountSyncer/maxBatchSize`` operations. Each is then its message's earliest operation, so
/// the order of each message's operations is kept; operations on different messages are not
/// tied together on the server, so sending them together changes nothing else.
///
/// Each operation of a batch has its own outcome, as if it had been sent alone: the look after
/// a flag change is one request for the whole batch, and an operation whose message it does not
/// find is dropped as ``MailStore/UndoReason/messageGone`` while the others are done; a move's
/// new UID is taken from the server's answer for its own message. A failure that concerns
/// every operation alike (one that may pass, one that needs the user, the mailbox gone or
/// reset) is applied to each, as for one operation. A failure that may concern only some of
/// them (a refusal, a message not found, a header too large) does not say which: the batch's
/// operations are then sent again one by one, in the same run, so that it is charged only to
/// the operations it concerns.
extension AccountSyncer {
  /// The most operations sent in one request.
  static let maxBatchSize = 250

  /// What sending a batch came to.
  struct BatchOutcome {
    /// The messages whose operations cannot go on now (see ``SendOutcome/waiting``).
    var waiting: Set<MessageID> = []
    /// Operations to send again one by one: the server failed the batch without saying which
    /// of them the failure concerns.
    var oneByOne: [PendingOperation] = []
  }

  /// Whether `next` goes in one request with `first` (see the type's documentation; the
  /// message and the state are checked by the queue).
  static func batchable(_ first: PendingOperation, _ next: PendingOperation) -> Bool {
    guard first.mailboxID == next.mailboxID, let firstUID = first.uid, let nextUID = next.uid,
      firstUID.uidValidity == nextUID.uidValidity
    else { return false }
    switch (first.kind, next.kind) {
    case (.setFlag(let flag, let value, _), .setFlag(let nextFlag, let nextValue, _)):
      return flag == nextFlag && value == nextValue
    case (.remove, .remove):
      return true
    case (.move(let target), .move(let nextTarget)):
      // A move under way resumes from its own step, alone.
      return target == nextTarget && first.progress == nil && next.progress == nil
    default:
      return false
    }
  }

  /// Whether `operation` may go in a batch with the moves whose match keys are in `keys`, which
  /// it then joins: any operation but a move may; a move only with a match key no other move of
  /// the batch has (``MatchKey`` of its stored header).
  ///
  /// The moves of one batch share one bound, so when the server does not name the new UIDs, only
  /// their keys tell their copies apart: two moves with one key (two copies of a message, with
  /// one Message-ID) would each take the first copy above the bound, whichever message it is.
  /// Sent one after the other instead, each reads its bound after the one before was sent, so
  /// the earlier one's copy is below the later one's bound and cannot be taken for it.
  func takesMatchKey(_ operation: PendingOperation, into keys: inout Set<MatchKey>)
    async throws -> Bool
  {
    guard case .move = operation.kind else { return true }
    guard let header = try await database.storedHeader(of: operation.messageID),
      let key = MatchKey(header)
    else { return false }
    return keys.insert(key).inserted
  }

  /// Sends a batch of two or more operations that ``batchable(_:_:)`` put together.
  func sendBatch(_ batch: [PendingOperation], _ mailboxes: [MailboxID: Mailbox]) async throws
    -> BatchOutcome
  {
    guard let first = batch.first, let uid = first.uid, let source = mailboxes[first.mailboxID]
    else { return BatchOutcome(oneByOne: batch) }
    let validity = MailboxValidity(uidValidity: uid.uidValidity)
    let uids = MessageUIDSet(uids: batch.compactMap(\.uid?.uid))
    switch first.kind {
    case .setFlag(let flag, let value, _):
      let edit = value ? FlagEdit(addFlags: flag) : FlagEdit(removeFlags: flag)
      do {
        try await usableSession().changeFlags(
          in: source.path, validity: validity, uids: uids, edit)
      } catch let error as MailProviderError {
        return try await failBatch(batch, error, target: nil)
      }
      // One look for the whole batch: a message deleted elsewhere is reported, the others done.
      let present: Set<UInt32>
      do {
        present = try await sourceHolding(uids, source, validity)
      } catch let error as MailProviderError {
        return try await failBatch(batch, error, target: nil)
      }
      for operation in batch {
        if let uid = operation.uid, present.contains(uid.uid) {
          try await database.completeOperation(operation.id, revision: operation.revision)
        } else {
          try await database.dropOperation(operation.id, reason: .messageGone)
        }
      }
      return BatchOutcome()

    case .append: return BatchOutcome(oneByOne: batch)

    case .remove:
      do {
        try await usableSession().removeMessages(in: source.path, validity: validity, uids: uids)
      } catch let error as MailProviderError where error.kind == .unsupported {
        // Marked deleted only, as for one removal.
        if error.sessionEnded { await closeSession() }
      } catch let error as MailProviderError {
        return try await failBatch(batch, error, target: nil)
      }
      for operation in batch {
        try await database.completeOperation(operation.id, revision: operation.revision)
      }
      return BatchOutcome()

    case .move(let targetID):
      guard let target = mailboxes[targetID] else { return BatchOutcome(oneByOne: batch) }
      return try await sendMoves(batch, from: source, validity, to: target)
    }
  }

  /// Steps 1 and 2 of moves to one target, in one request each (step 3 too, for copies the
  /// server named): one bound for all, saved with each move before anything is sent.
  private func sendMoves(
    _ batch: [PendingOperation], from source: Mailbox, _ validity: MailboxValidity,
    to target: Mailbox
  ) async throws -> BatchOutcome {
    let session = try await usableSession()
    let bound: (validity: UInt32, next: UInt32)
    do {
      bound = try await targetBound(target, session)
    } catch let error as MailProviderError where error.kind == .mailboxNotFound {
      if error.sessionEnded { await closeSession() }
      for operation in batch {
        try await database.dropOperation(operation.id, reason: .targetMailboxGone)
      }
      return BatchOutcome()
    } catch let error as MailProviderError {
      return try await failBatch(batch, error, target: nil)
    }
    let progress = MoveProgress(
      mode: session.writeSupport.move == .singleStep ? .single : .copy, step: .sent,
      targetValidity: bound.validity, targetNext: bound.next)
    var moving: [PendingOperation] = []
    for operation in batch where try await save(progress, of: operation) {
      moving.append(operation)
    }
    guard !moving.isEmpty else { return BatchOutcome() }
    try operationHook?(.progressSaved)
    let uids = MessageUIDSet(uids: moving.compactMap(\.uid?.uid))
    var outcome = BatchOutcome()

    switch progress.mode {
    case .single:
      let result: MoveResult
      do {
        result = try await usableSession().moveMessages(
          in: source.path, validity: validity, uids: uids, to: target.path)
      } catch let error as MailProviderError {
        // One by one, each looks at the source first (its step is `sent`).
        return try await failBatch(moving, error, target: target)
      }
      try operationHook?(.answered)
      for operation in moving {
        guard let uid = operation.uid else { continue }
        if let newUID = Self.newUID(of: uid, in: result.newUIDs) {
          if try await complete(operation, newUID) == .waiting {
            outcome.waiting.insert(operation.messageID)
          }
          continue
        }
        // As for one move: gone from the source, the target's sync finds it, or not;
        // otherwise looked at again as after a lost answer.
        if result.sources == .removed {
          try await save(progress.with(step: .awaiting, inSource: false), of: operation)
        }
        outcome.waiting.insert(operation.messageID)
      }
      return outcome

    case .append:
      // Never batched (an append has no UID).
      return BatchOutcome()

    case .copy:
      let newUIDs: NewUIDs
      do {
        newUIDs = try await usableSession().copyMessages(
          in: source.path, validity: validity, uids: uids, to: target.path)
      } catch let error as MailProviderError {
        let failed = try await failBatch(moving, error, target: target)
        // A copy that fails leaves the target as it was (RFC 3501): one by one, each starts
        // again rather than waiting for the target's sync.
        for operation in failed.oneByOne {
          try await database.setProgress(nil, of: operation.id)
        }
        return failed
      }
      try operationHook?(.answered)
      var copies: [ProvenCopy] = []
      var unproven: [PendingOperation] = []
      for operation in moving {
        guard let uid = operation.uid else { continue }
        guard let newUID = Self.newUID(of: uid, in: newUIDs) else {
          unproven.append(operation)
          continue
        }
        var copied = progress.with(step: .copied, newUID: newUID.uid)
        copied.targetValidity = newUID.uidValidity
        if try await save(copied, of: operation) {
          copies.append(ProvenCopy(operation: operation, uid: uid, progress: copied))
        }
      }
      if !copies.isEmpty {
        try operationHook?(.copyRecorded)
        outcome.waiting.formUnion(try await removeSources(copies, from: source))
      }
      guard !unproven.isEmpty else { return outcome }
      // Copied without a named UID, or not at all: the target's sync looks for them.
      let present: Set<UInt32>
      do {
        present = try await sourceHolding(
          MessageUIDSet(uids: unproven.compactMap(\.uid?.uid)), source, validity)
      } catch let error as MailProviderError where error.kind == .mailboxNotFound {
        if error.sessionEnded { await closeSession() }
        present = []
      } catch let error as MailProviderError {
        let failed = try await failBatch(unproven, error, target: nil)
        outcome.oneByOne += failed.oneByOne
        return outcome
      }
      for operation in unproven {
        let inSource = operation.uid.map { present.contains($0.uid) } ?? false
        try await save(progress.with(step: .awaiting, inSource: inSource), of: operation)
        outcome.waiting.insert(operation.messageID)
      }
      return outcome
    }
  }

  /// A failure of a batch's request. One that concerns every operation alike is applied to
  /// each, as ``fail(_:_:target:)`` does for one (it throws for one that may pass or needs the
  /// user); any other does not say which operation it concerns, and the batch is sent one by
  /// one.
  private func failBatch(
    _ batch: [PendingOperation], _ error: MailProviderError, target: Mailbox?
  ) async throws -> BatchOutcome {
    switch error.kind {
    case .transient, .cancelled, .authenticationRejected, .credentialsMissing,
      .secureConnectionFailed, .mailboxNotFound, .mailboxReset:
      for operation in batch { _ = try await fail(operation, error, target: target) }
      return BatchOutcome()
    case .messageNotFound, .permanent, .unsupported, .invalidRequest, .messageTooLarge:
      if Task.isCancelled { throw CancellationError() }
      if error.sessionEnded { await closeSession() }
      return BatchOutcome(oneByOne: batch)
    }
  }

  /// The UIDs of `uids` the source still holds (one fetch with minimal detail).
  private func sourceHolding(
    _ uids: MessageUIDSet, _ source: Mailbox, _ validity: MailboxValidity
  ) async throws -> Set<UInt32> {
    try await usableSession().fetchHeaders(
      in: source.path, validity: validity, uids: uids,
      options: HeaderFetchOptions(order: .ascending, batchSize: Self.maxBatchSize, detail: .minimal)
    ) { stream in
      var found = Set<UInt32>()
      // Read to the end: leaving a stream early ends the session.
      for try await batch in stream { found.formUnion(batch.map(\.uid)) }
      return found
    }
  }
}
