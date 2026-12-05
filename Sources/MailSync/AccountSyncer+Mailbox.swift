import Foundation
import MailModel
import MailProvider
import MailStore

/// Bringing one mailbox up to date.
///
/// ## What the stored sync state means
/// - `uidValidity`: the validity every stored UID belongs to.
/// - `uidNext` (N): every message with a UID below N is stored, except, while a first sync is
///   unfinished, the ones it has not reached yet, and the messages the provider could not read
///   at all, not even a minimal header (see `fetchAndStore`).
/// - `highestModSeq` (C): every stored message's flags are at least as recent as C, and every
///   message removed after C is reported by `fetchChanges(since: C)`. A message fetched after
///   the status that gave C is newer than C, so this holds for messages stored later too.
/// - `progressCursor`: set while a first sync (of the UIDs below N) is unfinished.
///
/// Every value is saved only after the work it vouches for is in the store, so an
/// interruption at any point leaves a state from which the next pass reaches the same result.
/// What remains to fetch is always computed from the stored UIDs (the provider's resume rule:
/// requested minus delivered), never from the last UID received.
///
/// ## The user's changes (0020)
/// Before anything else, at an unchanged validity, a sync serves the targeted re-fetches that
/// dropped operations asked for, and looks for the messages of moves into the mailbox that wait
/// for it; both ignore the unchanged-mailbox shortcut and the new-mail floor. Every batch it
/// stores is matched against the moves into the mailbox first, so the server's copy of a moved
/// message resolves the move instead of being stored a second time (see
/// `AccountSyncer+Operations.swift`).
extension AccountSyncer {
  /// The progress cursor of an unfinished first sync.
  static let initialSyncMarker = "initial-sync/1"

  func synchronize(_ mailbox: Mailbox, storedCount: Int?) async throws {
    let status = try await usableSession().status(of: mailbox.path)
    guard let current = MailboxSyncState(storing: status) else {
      throw MailProviderError(
        .unsupported, "the server's sync tokens for this mailbox do not fit the store",
        sessionEnded: false)
    }
    var state = try await database.syncState(of: mailbox.id)
    var known = MessageUIDSet()
    var storedCount = storedCount
    if let validity = current.uidValidity {
      try await prepareMoveResolution(
        into: mailbox, validity: validity, storedValidity: state.uidValidity)
    }
    defer {
      moveCandidates[mailbox.id] = nil
      heldBack[mailbox.id] = nil
    }
    if state.uidValidity != nil && state.uidValidity == current.uidValidity {
      // Targeted work first; the stored count is stale after it.
      let refetched = try await serveRefetchRequests(
        in: mailbox, validity: status.validity, state: state)
      let lookedUp = try await lookUpAwaitingMoves(
        in: mailbox, validity: status.validity, state: state)
      if refetched || lookedUp { storedCount = nil }
      if let storedCount, Self.isUnchanged(state, status: status, storedCount: storedCount) {
        return
      }
      known = MessageUIDSet(try await database.storedUIDRanges(in: mailbox.id))
    } else {
      // Never synchronised, or the server rebuilt the mailbox (new validity): start from
      // scratch, remembering where the server stands now.
      if state.uidValidity != nil { passState.mailboxWasReset = true }
      state = current
      if state.uidNext == nil {
        state.uidNext = try await firstUnusedUID(mailbox, status.validity)
      }
      state.progressCursor = Self.initialSyncMarker
      try await database.resetMailbox(mailbox.id, syncState: state)
    }
    progress = (mailbox.path, known.count, status.messageCount)
    publishProgress()

    // 1. Changes to the messages stored before this pass: flags and removals since C. Then
    //    C becomes the cursor of `status`, which was taken before the changes were fetched
    //    (changes made in between are reported again next time, harmlessly).
    if !known.isEmpty {
      let since = SyncPoint(
        validity: status.validity,
        cursor: state.highestModSequence.map { ChangeCursor(modSequence: $0) })
      try await applyChanges(in: mailbox, since: since, known: known)
      if state.highestModSequence != current.highestModSequence {
        state.highestModSequence = current.highestModSequence
        if let cursor = current.highestModSequence {
          try await database.applyFlagChanges(
            [], in: mailbox.id, syncState: MailboxSyncStateUpdate(highestModSequence: cursor))
        } else {
          // The server keeps no cursor any more: forget ours (the whole state is replaced).
          try await database.writeMessages([], to: mailbox.id, syncState: state)
        }
      }
    }

    // 2. New mail: the UIDs from N on that are not stored, oldest first. Then N becomes the
    //    next UID of `status`: every message below it existed when the fetch started, so the
    //    completed fetch delivered it (or skipped it as unreadable, see `fetchAndStore`).
    let floor = state.uidNext ?? 1
    if status.nextUID.map({ $0 > floor }) ?? true {
      let stored = MessageUIDSet(try await database.storedUIDRanges(in: mailbox.id))
      let wanted = MessageUIDSet([floor...UInt32.max]).subtracting(stored)
      let delivered = try await fetchAndStore(
        wanted, order: .ascending, in: mailbox, validity: status.validity, state: state)
      let next: UInt32
      if let nextUID = status.nextUID {
        next = nextUID
      } else {
        next = try await derivedNextUID(
          floor: floor, stored: stored, delivered: delivered, in: mailbox, status: status,
          state: state)
      }
      if next != state.uidNext {
        state.uidNext = next
        try await database.applyFlagChanges(
          [], in: mailbox.id, syncState: MailboxSyncStateUpdate(uidNext: next))
      }
    }

    // 3. The rest of an unfinished first sync: the UIDs below N that are not stored, newest
    //    first. Then the progress cursor is cleared.
    if state.progressCursor != nil {
      let ceiling = state.uidNext ?? 1
      if ceiling > 1 {
        let stored = MessageUIDSet(try await database.storedUIDRanges(in: mailbox.id))
        let wanted = MessageUIDSet([1...(ceiling - 1)]).subtracting(stored)
        try await fetchAndStore(
          wanted, order: .newestFirst, in: mailbox, validity: status.validity, state: state)
      }
      state.progressCursor = nil
      try await database.applyFlagChanges(
        [], in: mailbox.id, syncState: MailboxSyncStateUpdate(progressCursor: .clear))
    }
  }

  /// Whether a synchronised mailbox has certainly not changed since its state was saved: the
  /// same change cursor, next UID and message count. Then nothing is fetched at all.
  ///
  /// The count guards against a server whose cursor does not move on removals (CONDSTORE
  /// without QRESYNC is not required to); new mail moves the next UID.
  static func isUnchanged(_ state: MailboxSyncState, status: MailboxStatus, storedCount: Int)
    -> Bool
  {
    guard state.progressCursor == nil, let cursor = status.changeCursor?.modSequence,
      let nextUID = status.nextUID
    else { return false }
    return state.highestModSequence == cursor && state.uidNext == nextUID
      && status.messageCount == storedCount
  }

  /// For a backend that does not report the next UID, after the new mail (`floor` and up, minus
  /// `stored`) was fetched: one above the highest UID stored or delivered, once every UID below
  /// it is proven covered.
  ///
  /// The completed fetch delivered every requested message that existed when it started. UIDs
  /// below one stored before it started are therefore covered: a message missing there did not
  /// exist then, and never will, because UIDs are assigned in ascending order. A delivered
  /// message, though, may have arrived during the fetch, and a provider may have left out an
  /// earlier arrival while delivering it (the contract lets a call leave out messages that
  /// arrived after it started). So the requested UIDs between the highest stored one and the
  /// highest delivered one that were not delivered are fetched once more: a message arriving
  /// now gets a UID above every delivered one, so what this narrow fetch does not deliver does
  /// not exist and never will.
  private func derivedNextUID(
    floor: UInt32, stored: MessageUIDSet, delivered: MessageUIDSet, in mailbox: Mailbox,
    status: MailboxStatus, state: MailboxSyncState
  ) async throws -> UInt32 {
    guard let highest = stored.union(delivered).max else { return floor }
    if let highestDelivered = delivered.max {
      let lowest = max(floor, stored.max.map { $0 == UInt32.max ? $0 : $0 + 1 } ?? 1)
      if lowest < highestDelivered {
        let unproven = MessageUIDSet([lowest...highestDelivered]).subtracting(delivered)
        try await fetchAndStore(
          unproven, order: .ascending, in: mailbox, validity: status.validity, state: state)
      }
    }
    return max(floor, highest == UInt32.max ? UInt32.max : highest + 1)
  }

  /// For a backend that does not report the next UID: one above the highest UID in the mailbox.
  private func firstUnusedUID(_ mailbox: Mailbox, _ validity: MailboxValidity) async throws
    -> UInt32
  {
    let highest = try await usableSession().messageUIDs(in: mailbox.path, validity: validity).max
    guard let highest else { return 1 }
    return highest == UInt32.max ? UInt32.max : highest + 1
  }

  // MARK: Changes

  private struct FlagValue: Hashable {
    var flags: MessageFlags
    var keywords: Set<String>
  }

  /// Applies every change the provider reports since `since` for `known`, in transactions of
  /// up to a batch each. Flags replace the stored ones; removed messages are deleted.
  private func applyChanges(in mailbox: Mailbox, since: SyncPoint, known: MessageUIDSet)
    async throws
  {
    let session = try await usableSession()
    let limit = context.policy.batchSize
    let database = database
    try await session.fetchChanges(in: mailbox.path, since: since, known: known) { stream in
      var flags: [FlagValue: [UInt32]] = [:]
      var flagCount = 0
      var removed = MessageUIDSet()
      func flush() async throws {
        if flagCount > 0 {
          let changes = flags.map { value, uids in
            FlagChange(
              uids: uids, operation: .replace, flags: value.flags, keywords: value.keywords)
          }
          try await database.applyFlagChanges(changes, in: mailbox.id)
          flags = [:]
          flagCount = 0
        }
        if !removed.isEmpty {
          try await database.removeMessages(uidRanges: removed.ranges, in: mailbox.id)
          removed = MessageUIDSet()
        }
      }
      for try await change in stream {
        try Task.checkCancellation()
        switch change {
        case .flags(let uid, let messageFlags, let keywords):
          flags[FlagValue(flags: messageFlags, keywords: keywords), default: []].append(uid)
          flagCount += 1
        case .removed(let uids):
          removed = removed.union(uids)
        }
        if flagCount >= limit || removed.ranges.count >= limit { try await flush() }
      }
      try await flush()
    }
  }

  // MARK: Headers

  /// Fetches the headers of `wanted` in batches and stores each batch with `state` in one
  /// transaction. Follows the provider's recipe for headers it cannot take in full (too large
  /// for its limits, or unreadable, ``MailProviderError/Kind/messageTooLarge``): they are stored
  /// with minimal detail at the end. A message whose minimal header cannot be read either is
  /// skipped: it is not stored, and once this fetch completes no later pass asks for it again
  /// (only a mailbox synchronised from scratch does). The provider reports that only when the
  /// server sends unreadable data for what the server itself sets (flags, date, size), never
  /// because of what a message's sender wrote.
  ///
  /// Each such error ends the session. After ``SyncPolicy/headerRecoveryLimit`` of them (at
  /// least 2), the messages named so far are still stored minimal (one more attempt), then this
  /// throws a ``MailProviderError/Kind/transient`` error (in a ``DescribedFailure``, reported as
  /// ``SyncIssue/Reason/unreadableHeaders(path:count:)``): the mailbox fails for this pass, and
  /// the next pass goes on from what is stored (after the base retry delay when the mailbox
  /// advanced in this pass, see ``AccountSyncer/PassState/recoveryProgressed``). So one call
  /// ends at most `limit + 1` sessions on such errors, whatever the server sends. With a budget
  /// of at least 2, the first error is always followed through (an unnamed one by an attempt in
  /// batches of one, which stores the messages before the culprit and names it), so a call
  /// stores at least the first culprit when its minimal header can be read. Only then does a
  /// pass make progress: when the minimal headers cannot be read either, it stores nothing.
  ///
  /// - Returns: The UIDs stored, and the UIDs skipped as unreadable.
  @discardableResult
  func fetchAndStore(
    _ wanted: MessageUIDSet, order: HeaderFetchOptions.Order, in mailbox: Mailbox,
    validity: MailboxValidity, state: MailboxSyncState
  ) async throws -> MessageUIDSet {
    guard !wanted.isEmpty else { return MessageUIDSet() }
    var recoveries = HeaderRecoveries(limit: max(context.policy.headerRecoveryLimit, 2))
    let full = try await fetchAndStore(
      wanted, detail: .full, order: order, in: mailbox, validity: validity, state: state,
      recoveries: &recoveries)
    var delivered = full.delivered
    var complete = full.complete
    var skipped = MessageUIDSet()
    if !full.named.isEmpty {
      let minimal = try await fetchAndStore(
        full.named, detail: .minimal, order: order, in: mailbox, validity: validity,
        state: state, recoveries: &recoveries)
      delivered = delivered.union(minimal.delivered)
      skipped = minimal.named
      complete = complete && minimal.complete
    }
    guard complete else {
      // The mailbox advanced: the pass made progress, and the next one need not wait longer
      // (``AccountSyncer/PassState/recoveryProgressed``).
      passState.recoveryProgressed = await advancedInThisPass(mailbox)
      throw DescribedFailure(
        error: MailProviderError(
          .transient,
          "\(recoveries.used) header responses in \(mailbox.path) could not be taken in full "
            + "or read at all (each ends the session); what arrived is stored, the next pass "
            + "goes on",
          sessionEnded: false),
        reason: .unreadableHeaders(path: mailbox.path, count: recoveries.used))
    }
    return delivered.union(skipped)
  }

  /// Whether `mailbox` really advanced in this pass: more of its messages are stored than when
  /// the pass came to it, and the pass did not delete its local copy. Messages stored in this
  /// pass alone prove nothing: they may be ones the pass deleted itself (a new validity, a
  /// reported removal) and stored again. When the store cannot tell, it did not.
  private func advancedInThisPass(_ mailbox: Mailbox) async -> Bool {
    guard !passState.mailboxWasReset,
      let ranges = try? await database.storedUIDRanges(in: mailbox.id)
    else { return false }
    return MessageUIDSet(ranges).count > passState.mailboxStoredAtStart
  }

  /// The errors about one message's header that one fetch has recovered from, and how many it
  /// may.
  struct HeaderRecoveries {
    let limit: Int
    var used = 0

    var isExhausted: Bool { used >= limit }
  }

  /// One run of the provider's recipe at one detail level: fetches `wanted` in batches, stores
  /// each batch, and sets aside the messages that ``MailProviderError/Kind/messageTooLarge``
  /// errors name. Counts each such error in `recoveries`, and stops once they are exhausted (a
  /// run whose budget is already spent still makes one attempt).
  ///
  /// - Returns: The UIDs stored, the UIDs set aside, and whether every message of `wanted` was
  ///   either (`false` when it stopped on the budget).
  private func fetchAndStore(
    _ wanted: MessageUIDSet, detail: HeaderFetchOptions.Detail,
    order: HeaderFetchOptions.Order, in mailbox: Mailbox, validity: MailboxValidity,
    state: MailboxSyncState, recoveries: inout HeaderRecoveries
  ) async throws -> (delivered: MessageUIDSet, named: MessageUIDSet, complete: Bool) {
    let original = HeaderFetchOptions(
      order: order, batchSize: context.policy.batchSize, detail: detail)
    var options = original
    // The recipe's two sets, kept across attempts.
    var delivered = MessageUIDSet()
    var named = MessageUIDSet()
    while true {
      let remaining = wanted.subtracting(delivered).subtracting(named)
      if remaining.isEmpty { return (delivered, named, true) }
      let session = try await usableSession()
      do {
        let leftEarly = try await session.fetchHeaders(
          in: mailbox.path, validity: validity, uids: remaining, options: options
        ) { stream in
          var deliveredInAttempt = 0
          for try await batch in stream {
            try await store(batch, in: mailbox, state: state)
            delivered = delivered.union(MessageUIDSet(uids: batch.map(\.uid)))
            deliveredInAttempt += batch.count
            // In batches of one after an unnamed error: past the failed batch, go back to the
            // original batch size.
            if options.batchSize < original.batchSize
              && deliveredInAttempt >= original.batchSize
            {
              return true
            }
          }
          return false
        }
        if leftEarly {
          options = original
          continue
        }
        return (delivered, named, true)
      } catch let error as MailProviderError where error.kind == .messageTooLarge {
        recoveries.used += 1
        if let uid = error.uid {
          guard remaining.contains(uid) else {
            throw MailProviderError(
              .permanent, "the provider named UID \(uid) as too large, which was not requested",
              sessionEnded: false)
          }
          named.insert(uid)
          options = original
        } else {
          guard options.batchSize > 1 else {
            throw MailProviderError(
              .permanent, "the provider did not name a too-large header in a batch of one",
              sessionEnded: false)
          }
          options.batchSize = 1
        }
        if recoveries.isExhausted { return (delivered, named, false) }
      }
    }
  }

  private func store(_ batch: [MessageHeader], in mailbox: Mailbox, state: MailboxSyncState)
    async throws
  {
    try Task.checkCancellation()
    let unmatched = try await resolveMoves(in: batch, into: mailbox)
    try await database.writeMessages(unmatched, to: mailbox.id, syncState: state)
    if var current = progress, current.path == mailbox.path {
      current.stored += batch.count
      progress = current
      publishProgress()
    }
  }

  func publishProgress() {
    guard let progress else { return }
    hub.updateMailbox(id, progress.path) { status in
      status.activity = .syncing(
        stored: progress.stored, total: max(progress.total, progress.stored))
    }
  }
}
