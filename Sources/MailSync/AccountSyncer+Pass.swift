import Foundation
import MailModel
import MailProvider
import MailStore
import MailTrace

/// One pass over an account: read the mailbox list, then bring each mailbox up to date, the
/// inbox first.
///
/// ## Failures that may pass
/// A transient failure (a dropped connection, a timeout) while working on one mailbox ends
/// only that operation or session: the mailbox is marked failed for this pass and the pass goes
/// on with the next mailbox, on a new session. A mailbox that always fails thus never keeps the
/// ones after it from syncing. A pass with such a failure ends as failed (``IncompletePass``):
/// the account waits with the usual backoff, and the next pass tries every mailbox again. One
/// exception: when the pass went through every mailbox and every such failure was a header
/// fetch that ran out of its recovery budget (``SyncPolicy/headerRecoveryLimit``) while its
/// mailbox advanced (more messages stored than when the pass came to it, its local copy not
/// deleted in the pass), the pass made progress, and the next comes after the base retry delay
/// without growing the backoff, at most ``SyncPolicy/headerRecoveryQuickRetriesPerDay`` times
/// in 24 hours. A flood of unreadable headers is then worked through a budget per pass at that
/// pace, instead of over hours of growing delays, while a server that sends nothing readable,
/// or whose mailbox loses what each pass stored, still backs off. A pass that the limits below
/// end early is not such a pass, whatever its failures were: it backs off as usual.
///
/// Failures of the account as a whole end the pass at once: opening a session or signing in,
/// listing the mailboxes (``AccountFailure``), and
/// ``SyncPolicy/consecutiveMailboxFailureLimit`` mailboxes in a row failing with a transient
/// error, which means the connection, not a mailbox, fails. So an offline device does not walk
/// through every mailbox reconnecting. Each such failure costs a new session, so a pass also
/// ends after ``SyncPolicy/mailboxFailuresPerPassLimit`` of them in all, in a row or not (a
/// server refusing every other mailbox).
extension AccountSyncer {
  /// How many times one mailbox is attempted in a pass when the server says to rebuild it,
  /// that it vanished, or that a message vanished. Bounded, so a confused server cannot keep
  /// the engine busy.
  static let mailboxAttemptsPerPass = 3

  func pass() async throws {
    // `sync.pass`, ended however the pass ends; its value is the number of mailboxes listed.
    let tracer = context.tracer
    let traced = tracer.begin(.syncPass)
    var listed = 0
    defer { tracer.end(traced, value: listed) }
    hub.update(id) { status in
      status.activity = .syncing(completed: 0, total: 0)
      status.nextSync = nil
    }
    let mailboxes = try await refreshMailboxList()
    listed = mailboxes.count
    let storedCounts = Dictionary(
      try await database.mailboxes(of: id).map { ($0.id, $0.identifiedCount) },
      uniquingKeysWith: { first, _ in first })
    var firstFailure: (error: MailProviderError, issue: SyncIssue)?
    var everyFailureProgressed = true
    var failuresInARow = 0
    var failures = 0
    let failureLimit = max(context.policy.consecutiveMailboxFailureLimit, 1)
    let failuresPerPass = max(context.policy.mailboxFailuresPerPassLimit, 1)
    // The mailboxes brought up to date, with when their sync began.
    var synced: [MailboxID: Date] = [:]
    for (index, mailbox) in mailboxes.enumerated() {
      try Task.checkCancellation()
      hub.update(id) { $0.activity = .syncing(completed: index, total: mailboxes.count) }
      // Deleted locally by a listing during this pass: it no longer exists on the server.
      guard passState.listed.contains(mailbox.path) else { continue }
      if let issue = stoppedMailboxes[mailbox.path] {
        hub.updateMailbox(id, mailbox.path) { $0.activity = .needsAttention(issue) }
        continue
      }
      passState.recoveryProgressed = false
      passState.mailboxStoredAtStart = storedCounts[mailbox.id] ?? 0
      passState.mailboxWasReset = false
      do {
        if let started = try await syncMailbox(mailbox, storedCount: storedCounts[mailbox.id]) {
          synced[mailbox.id] = started
        }
        failuresInARow = 0
      } catch {
        guard !Task.isCancelled, let failure = Self.failureEndingOnlyTheMailbox(error) else {
          throw error
        }
        if !passState.recoveryProgressed { everyFailureProgressed = false }
        markFailed(mailbox, failure.issue)
        // The next mailbox starts on a new session.
        await closeSession()
        firstFailure = firstFailure ?? failure
        failuresInARow += 1
        failures += 1
        if failuresInARow >= failureLimit || failures >= failuresPerPass { throw error }
      }
    }
    hub.update(id) { $0.activity = .syncing(completed: mailboxes.count, total: mailboxes.count) }
    passState.headersFinished = context.clock.now
    // Whatever failed elsewhere: a Sent mailbox brought up to date is looked in.
    await lookForSentCopies(in: synced)
    if let firstFailure {
      throw IncompletePass(
        error: firstFailure.error, issue: firstFailure.issue,
        madeProgress: everyFailureProgressed)
    }
  }

  /// Whether a failure while working on one mailbox ends only what was being done for it (an
  /// operation, or the session), so the pass can go on with the next mailbox: the kinds that
  /// may pass. A `cancelled` error reaches here only when the engine's task was not cancelled.
  static func endsOnlyTheMailbox(_ error: MailProviderError) -> Bool {
    error.kind == .transient || error.kind == .cancelled
  }

  /// The provider's error and the issue to report, when `error` ends only the mailbox (see
  /// ``endsOnlyTheMailbox(_:)``); `nil` otherwise.
  static func failureEndingOnlyTheMailbox(_ error: any Error)
    -> (error: MailProviderError, issue: SyncIssue)?
  {
    if let failure = error as? DescribedFailure, endsOnlyTheMailbox(failure.error) {
      return (failure.error, failure.issue)
    }
    if let error = error as? MailProviderError, endsOnlyTheMailbox(error) {
      return (error, SyncIssue(error))
    }
    return nil
  }

  // MARK: Mailbox list

  /// Reads the account's mailboxes from the server and makes the store match: new mailboxes are
  /// added, roles and delimiters updated, and mailboxes gone from the server deleted with
  /// their messages. Only mailboxes that can hold messages are stored.
  ///
  /// - Returns: The stored mailboxes in the order they are synchronised.
  @discardableResult
  func refreshMailboxList() async throws -> [Mailbox] {
    let listing: [ProviderMailbox]
    do {
      listing = try await usableSession().listMailboxes()
    } catch let error as MailProviderError {
      throw AccountFailure(error: error)
    }
    // The contract lists the inbox exactly once; a listing without it is broken, and taking it
    // at its word would delete the local copy of every mailbox. Nothing is changed, and the
    // pass ends as a failure of the account that may pass: a server in the middle of
    // maintenance, or whose storage is briefly unavailable, can return an odd or empty listing
    // and a correct one later. So the account retries with the usual growing delays (up to
    // ``SyncPolicy/retryMaximumDelay``, so a server that keeps listing no inbox is asked rarely)
    // and recovers without the user, instead of waiting for them as a permanent failure would.
    guard listing.contains(where: { $0.path == "INBOX" }) else {
      throw AccountFailure(
        error: MailProviderError(
          .transient, Self.listingWithoutInbox(listing), sessionEnded: false),
        reason: .listingWithoutInbox(listed: listing.count))
    }
    var seen = Set<String>()
    let descriptors = listing.filter { $0.isSelectable && seen.insert($0.path).inserted }
      .map(\.descriptor)
    let stored = Self.syncOrder(try await database.upsertMailboxes(descriptors, for: id))
    passState.listed = Set(stored.map(\.path))
    stoppedMailboxes = stoppedMailboxes.filter { passState.listed.contains($0.key) }
    hub.update(id) { status in
      let previous = Dictionary(
        status.mailboxes.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
      status.mailboxes = stored.map { mailbox in
        var entry =
          previous[mailbox.path] ?? MailboxSyncStatus(path: mailbox.path, role: mailbox.role)
        entry.role = mailbox.role
        return entry
      }
    }
    return stored
  }

  /// The description of a mailbox listing without an inbox.
  static func listingWithoutInbox(_ listing: [ProviderMailbox]) -> String {
    listing.isEmpty
      ? "the server listed no mailboxes; nothing was changed locally"
      : "the server's mailbox list (\(listing.count) mailboxes) has no inbox; nothing was "
        + "changed locally"
  }

  /// The inbox first, then the mailboxes people look at most, then the rest by path, and the
  /// large or least useful ones (junk, trash, all mail) last.
  ///
  /// The background download ranks the mailboxes' roles the same way, in the store's query
  /// (`MailDatabase.queueOrder`), but compares paths byte by byte where this compares them as
  /// Swift strings (by Unicode canonical equivalence): the two orders differ only for paths not
  /// in NFC form, and nothing depends on their agreeing. A test checks that they agree on the
  /// ranks and on ASCII paths.
  static func syncOrder(_ mailboxes: [Mailbox]) -> [Mailbox] {
    func rank(_ mailbox: Mailbox) -> Int {
      if mailbox.path == "INBOX" { return 0 }
      switch mailbox.role {
      case .inbox: return 0
      case .sent: return 1
      case .drafts: return 2
      case .archive: return 3
      case .flagged: return 4
      case .none: return 5
      case .junk: return 6
      case .trash: return 7
      case .allMail: return 8
      }
    }
    return mailboxes.sorted { (rank($0), $0.path) < (rank($1), $1.path) }
  }

  // MARK: One mailbox, with its failures

  /// Brings one mailbox up to date, handling the failures that concern only this mailbox and
  /// that another attempt in the same pass may resolve. Transient failures are thrown to the
  /// pass, failures of the account to the loop.
  ///
  /// - Returns: When the attempt that brought the mailbox up to date began; `nil` when it was
  ///   not brought up to date (marked failed, stopped, or gone from the server).
  @discardableResult
  func syncMailbox(_ mailbox: Mailbox, storedCount: Int?) async throws -> Date? {
    // `sync.mailbox`, ended however this ends.
    let tracer = context.tracer
    let traced = tracer.begin(.syncMailbox)
    defer { tracer.end(traced) }
    var attempts = 0
    var shortcut = storedCount
    while true {
      attempts += 1
      let started = context.clock.now
      do {
        try await synchronize(mailbox, storedCount: shortcut)
        progress = nil
        let now = context.clock.now
        hub.updateMailbox(id, mailbox.path) { status in
          status.activity = .idle
          status.lastSuccessfulSync = now
        }
        return started
      } catch {
        progress = nil
        if Task.isCancelled || error is CancellationError { throw error }
        guard let failure = error as? MailProviderError else { throw error }
        let issue = SyncIssue(failure)
        // The stored count may be stale after what follows.
        shortcut = nil
        let again = attempts < Self.mailboxAttemptsPerPass
        switch failure.kind {
        case .mailboxReset:
          // The local copy is invalid: delete it and synchronise from scratch.
          try await database.resetMailbox(mailbox.id)
          passState.mailboxWasReset = true
          if again { continue }
          markFailed(mailbox, issue)
          return nil
        case .mailboxNotFound:
          if !passState.relisted {
            passState.relisted = true
            try await refreshMailboxList()
            // Gone from the server: the listing deleted the local copy.
            guard passState.listed.contains(mailbox.path) else { return nil }
            if again { continue }
          }
          markFailed(mailbox, issue)
          return nil
        case .messageNotFound:
          if let uid = failure.uid {
            try await database.removeMessages(uids: [uid], in: mailbox.id)
            if again { continue }
          }
          markFailed(mailbox, issue)
          return nil
        case .invalidRequest:
          // A bug in the engine: loud in debug builds and tests, and in release the mailbox
          // stops on a fresh session instead of risking a loop.
          context.reportBug("the engine used a session wrongly in \(mailbox.path): \(issue)")
          await closeSession()
          stop(mailbox, issue)
          return nil
        case .permanent, .unsupported, .messageTooLarge:
          // Retrying the same request will not help (a too-large header outside the header
          // recipe means the provider broke its contract).
          stop(mailbox, issue)
          return nil
        case .transient, .cancelled, .authenticationRejected, .credentialsMissing,
          .secureConnectionFailed:
          throw error
        }
      }
    }
  }

  private func markFailed(_ mailbox: Mailbox, _ issue: SyncIssue) {
    hub.updateMailbox(id, mailbox.path) { $0.activity = .failed(issue) }
  }

  private func stop(_ mailbox: Mailbox, _ issue: SyncIssue) {
    stoppedMailboxes[mailbox.path] = issue
    hub.updateMailbox(id, mailbox.path) { $0.activity = .needsAttention(issue) }
  }
}
