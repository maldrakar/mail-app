import Foundation
import MailModel
import MailProvider
import MailStore

/// The background download of message bodies (0015), between passes.
///
/// ## What is downloaded
/// The bodies of the account's messages received inside its retention period (every message
/// when it keeps everything), that are not stored yet, whose header declares at most
/// ``SyncPolicy/backgroundBodySizeLimit`` bytes (larger ones are left for on demand), and that
/// the download has not set aside. The inbox comes first, then the other mailboxes, and junk,
/// trash and all mail last; within each group one mailbox after the other, by the role ranks of
/// a pass (`syncOrder`) and then by path, newest first within each mailbox (a mailbox's bodies
/// all come before the next one's, however much older), so that the server is asked
/// to switch mailboxes as rarely as possible. One body at a time: the queue is the store itself (the next body is read from it each time), so it resumes
/// after any interruption without state of its own.
///
/// ## When
/// After a pass that went through the mailboxes, on that pass's session, until the queue is
/// empty. The pass is reported finished before (``AccountSyncStatus/finishedPasses``); the
/// download reports itself in ``AccountSyncStatus/bodies``. It gives way, between two bodies,
/// to the next pass when that is due or asked for (sync now, new settings), so new mail waits
/// for at most one body, and to on-demand fetches, until they are done. After a run that failed,
/// it waits for its backoff (below), across passes.
///
/// ## Failures of one body
/// - The connection dropped, or the server stopped answering, before any byte of the body: this
///   says nothing certain about the body. The run goes on with the next body (on a new
///   session) and does not ask for this one again. The failure counts against the body
///   (separately from the attempts below) only with evidence that the connection works: the
///   pass just before succeeded (the first run after it only, so a pass vouches for one failure
///   per body), or another body was downloaded in the same run. After ``SyncPolicy/bodyNoByteFailureLimit`` counted failures
///   in a row (from zero again once the body is stored) the body is set aside for
///   ``SyncPolicy/bodyCoolDown``. In an outage (no pass succeeded and nothing was downloaded)
///   nothing counts, and nothing is set aside.
/// - The connection dropped after part of the body arrived: an attempt against the body; the
///   run ends and is tried again after the backoff, this body first. After
///   ``SyncPolicy/bodyAttemptLimit`` attempts the body is set aside for the cool-down.
/// - The server broke the session (a protocol violation): an attempt against the body; the run
///   goes on with the next body. The server lacks something the request needs: an attempt
///   against the body, and the run ends (tried again after the backoff).
/// - The server refused the body on a session that goes on (`NO`, `BAD`): perhaps the mailbox
///   (locked, say) or the request rather than the message. The body is set aside for the
///   cool-down and its mailbox is skipped for the rest of the run, so a run makes at most one
///   refused fetch per mailbox. When a body of the same mailbox is stored afterwards (the mailbox
///   works), the refused bodies of that mailbox are tried again at once, and a body refused
///   again then is given up for good. A mailbox that refuses everything never gives a body up.
/// - The provider cannot take the response that carries the body
///   (``MailProvider/MailProviderError/Kind/messageTooLarge``: for IMAP an element of the FETCH
///   response over its response size limit, such as a body sent as a quoted string; the body
///   literal itself is streamed and has no limit, so a large body never fails this way): given
///   up for good (`bodyFailure` `messageTooLarge`), and the run goes on with the next body, on
///   a new session. Asking again would get the same answer, every cool-down, for ever.
/// - The message is gone: it is deleted locally; the mailbox was reset: its local copy is
///   deleted (the next pass synchronises it again); the mailbox is gone: it is skipped until
///   the next pass lists the mailboxes again.
/// - Opening a session failed: never about the body, which is left as it is. A failure that
///   may pass ends the run (tried again after the backoff); a sign-in failure holds the account
///   as a pass does (``AccountSyncer/hold(_:namedSince:)``); anything else stops the download
///   until the next pass.
/// - Local storage (a full disk): reported in the status; the run ends, tried again after the
///   backoff.
///
/// A body is given up for good only when the provider cannot take its response, or it is
/// refused again after its mailbox served another body; on demand still tries it. A body set
/// aside counts in ``BodyDownloadStatus/failedCount`` until its cool-down ends.
///
/// ## Sessions and backoff
/// - A run uses the pass's session, and opens a new one after each session it loses. After
///   ``SyncPolicy/mailboxFailuresPerPassLimit`` lost sessions it ends as failed, so a run opens
///   at most that many sessions (and fails to open at most one more).
/// - A run that ends failed, or that downloads nothing after a body failed (whether it
///   finished the queue or gave way to a pass or an on-demand fetch), made no progress and is
///   followed by a backoff: ``SyncPolicy/bodyRetryDelay(attempt:random:)`` of the number of
///   such runs in a row, doubling from ``SyncPolicy/retryBaseDelay`` to
///   ``SyncPolicy/bodyRetryMaximumDelay``, and carried across passes (a pass due meanwhile
///   syncs headers; its download waits for the backoff). A body downloaded resets it (by the
///   download, or on demand: the download then goes on once no on-demand fetch runs), and so
///   does an explicit request (start, sync now, an update of the account). A header pass alone
///   does not: headers coming says nothing about bodies failing.
/// - So, without progress, runs come at most every ``SyncPolicy/bodyRetryMaximumDelay`` from
///   the thirteenth such run in a row on, less the jitter (``SyncPolicy/retryJitter``, at most
///   half): with the defaults (5 s doubling to 4 hours), at most 12 runs a day (8 on average),
///   each opening at most 5 sessions, so at most 60 sessions a day (40 on average), besides
///   the passes' own sessions (one per pass, 288 a day at 5 minutes). The doubling up to the
///   maximum takes 12 runs over 2.8 to 5.7 hours, so the first day of such a failure has at
///   most 23 runs (115 sessions). (With the pass's maximum of 15 minutes as before, it
///   was 96 to 192 runs a day, 480 to 960 sessions.) A run that downloads a body resets the
///   backoff, so it can come sooner only while there are bodies to download; a run stopped
///   (settings, a bug) waits for the next pass.
///
/// ## Tidying
/// Local work, without a connection, at every pass and every periodic interval in between (also
/// while the account waits for the user or is offline): files and records are reconciled once
/// per run of the account's task, bodies of messages now outside the retention period are
/// evicted (except those opened in the last ``SyncPolicy/openedBodyGracePeriod``; headers
/// stay), and the files listed for deletion are deleted. Only the process that syncs does this
/// (see ``BodyStore``).
extension AccountSyncer {
  /// Which bodies the background download wants at `now`.
  func bodyWindow(at now: Date) -> BodyWindow {
    context.policy.bodyWindow(for: account.bodyRetention, at: now)
  }

  // MARK: Tidying

  /// The local work on the account's body files (see the type's documentation).
  func maintainBodies() async throws {
    guard let bodies = context.bodies else { return }
    if !bodiesReconciled {
      try await bodies.reconcile(account: id)
      bodiesReconciled = true
    }
    try await evictBodies()
    try await bodies.collectGarbage(account: id)
    try await publishBodyCounts(downloading: false)
  }

  /// ``maintainBodies()``, reporting a failure in the status.
  func tidyBodies() async {
    do {
      try await maintainBodies()
    } catch {
      reportStorage(error)
    }
  }

  /// Evicts the bodies outside the retention period (see the type's documentation).
  func evictBodies() async throws {
    let now = context.clock.now
    guard let notBefore = bodyWindow(at: now).notBefore else { return }
    let openedSince = now.addingTimeInterval(-context.policy.openedBodyGracePeriod.timeInterval)
    try await database.evictBodies(
      of: id, receivedBefore: notBefore, keepingOpenedSince: openedSince)
  }

  // MARK: Downloading

  /// What one run of the download has seen.
  private struct BodyRun {
    var skippedMailboxes = Set<MailboxID>()
    /// Bodies not asked for again in this run (their download failed).
    var skippedMessages = Set<MessageID>()
    /// Bodies whose download failed before their first byte, in this run.
    var failedBeforeAnyByte = Set<MessageID>()
    var sessionsLost = 0
    var downloaded = 0
    /// Whether a body's download failed (a refusal, a dropped connection, ...).
    var hadFailure = false
  }

  /// Downloads queued bodies until the queue is empty, the next pass is due at `deadline` or
  /// asked for, an on-demand fetch or a send of the user's changes waits, or a failure ends the
  /// run (see the type's documentation). Settles what the run saw: failures before the first
  /// byte, and the backoff.
  ///
  /// - Parameter afterSuccessfulPass: Whether the pass before this run succeeded, and no run
  ///   since it counted that as evidence.
  /// - Throws: Only `CancellationError` (or a simulated crash in tests).
  func downloadQueuedBodies(until deadline: Date?, afterSuccessfulPass: Bool) async throws
    -> BodyDownloadEnd
  {
    guard let bodies = context.bodies else { return .finished }
    let namedBefore = namedRequests
    var run = BodyRun()
    let sessionLimit = max(context.policy.mailboxFailuresPerPassLimit, 1)
    var counts = (try? await publishBodyCounts(downloading: true)) ?? BodyCounts()
    var end = BodyDownloadEnd.finished
    loop: while true {
      if Task.isCancelled {
        publish(counts, downloading: false)
        throw CancellationError()
      }
      if isRunning && (triggered || deadline.map({ context.clock.now >= $0 }) ?? false) {
        end = .interrupted
        break
      }
      if onDemandRunning > 0
        || (operationsMayInterrupt && operationsDue(at: context.clock.now))
      {
        // An on-demand fetch, or the user's changes, go first.
        end = .interrupted
        break
      }
      let target: BodyTarget?
      do {
        target = try await database.bodyQueue(
          of: id, window: bodyWindow(at: context.clock.now),
          excludingMailboxes: run.skippedMailboxes, excludingMessages: run.skippedMessages,
          limit: 1
        ).first
      } catch {
        end = reportStorage(error)
        break
      }
      guard let target else {
        do {
          // Files of messages deleted meanwhile (gone from the server, a reset mailbox).
          try await bodies.collectGarbage(account: id)
        } catch {
          end = reportStorage(error)
        }
        break
      }
      do {
        let body = try await downloadBody(
          target, on: try await usableSession(), into: bodies, opened: false, progress: nil)
        run.downloaded += 1
        counts.queued = max(counts.queued - 1, 0)
        counts.queuedBytes = max(counts.queuedBytes - (target.declaredSize ?? 0), 0)
        counts.downloaded += 1
        counts.downloadedBytes += body.size
        publish(counts, downloading: true)
        hub.update(id) { $0.bodies.storageIssue = nil }
        continue
      } catch is BodyRowGone {
        // Deleted while it was downloaded (its file is deleted too).
      } catch let failure as BodyDownloadFailure where !Task.isCancelled {
        run.skippedMessages.insert(target.messageID)
        if let decided = await handleBodyFailure(
          failure.error, received: failure.received, target, &run, namedBefore)
        {
          end = decided
          break loop
        }
        if failure.error.sessionEnded {
          await closeSession()
          run.sessionsLost += 1
        }
        if run.sessionsLost >= sessionLimit {
          end = .failed(failure.error)
          break loop
        }
      } catch let failure as AccountFailure where !Task.isCancelled {
        // Opening the session failed: nothing about the body.
        end = await handleSessionFailure(failure.error, namedBefore)
        break loop
      } catch {
        if Task.isCancelled || error is CancellationError || error is SimulatedCrash {
          publish(counts, downloading: false)
          throw error
        }
        end = reportStorage(error)
        break loop
      }
      counts =
        (try? await database.bodyCounts(of: id, window: bodyWindow(at: context.clock.now)))
        ?? counts
      publish(counts, downloading: true)
    }
    end = await settle(run, end, afterSuccessfulPass: afterSuccessfulPass)
    counts =
      (try? await database.bodyCounts(of: id, window: bodyWindow(at: context.clock.now)))
      ?? counts
    publish(counts, downloading: false, completed: end.isFinished)
    return end
  }

  /// Counts the run's failures before the first byte when there is evidence that the
  /// connection works, and sets the backoff (see the type's documentation).
  private func settle(_ run: BodyRun, _ end: BodyDownloadEnd, afterSuccessfulPass: Bool) async
    -> BodyDownloadEnd
  {
    var end = end
    let now = context.clock.now
    if !run.failedBeforeAnyByte.isEmpty && (afterSuccessfulPass || run.downloaded > 0) {
      do {
        try await database.recordBodyNoByteFailures(
          Array(run.failedBeforeAnyByte), limit: context.policy.bodyNoByteFailureLimit,
          setAsideUntil: now.addingTimeInterval(context.policy.bodyCoolDown.timeInterval))
      } catch {
        let stored = reportStorage(error)
        if case .finished = end { end = stored }
      }
    }
    if run.downloaded > 0 {
      bodyRetryAttempt = 0
      bodyRetryAt = nil
    }
    // No progress: failed, or a body failed and none came (also when the run gave way: a
    // server whose every body fetch hangs until a timeout reaches the next pass first).
    let failedRun: Bool
    switch end {
    case .failed: failedRun = true
    case .finished, .interrupted: failedRun = run.hadFailure && run.downloaded == 0
    case .stopped, .held: failedRun = false
    }
    if failedRun {
      bodyRetryAttempt += 1
      bodyRetryAt = now.addingTimeInterval(
        context.policy.bodyRetryDelay(attempt: bodyRetryAttempt, random: context.random()))
    }
    return end
  }

  /// Handles a provider failure of one body's fetch (see the type's documentation).
  ///
  /// - Parameter received: The bytes of the body that had arrived.
  /// - Returns: How the run ends, or `nil` when it goes on with the next body.
  private func handleBodyFailure(
    _ error: MailProviderError, received: Int64, _ target: BodyTarget, _ run: inout BodyRun,
    _ namedBefore: UInt64
  ) async -> BodyDownloadEnd? {
    let issue = SyncIssue(error)
    let coolDownEnd = context.clock.now.addingTimeInterval(
      context.policy.bodyCoolDown.timeInterval)
    do {
      switch error.kind {
      case .transient, .cancelled:
        run.hadFailure = true
        guard received > 0 else {
          // Nothing certain about the body: the run goes on with the next one; this one
          // counts only with evidence that the connection works (``settle``).
          run.failedBeforeAnyByte.insert(target.messageID)
          return nil
        }
        // Part of it arrived, so the connection worked: an attempt against the body, and the
        // run is tried again after the backoff, this body first.
        await closeSession()
        try await recordAttemptFailed(target)
        return .failed(error)
      case .permanent where !error.sessionEnded:
        // Refused (`NO`, `BAD`): perhaps by the mailbox rather than for the message. Given up
        // for good only when refused again after the mailbox served another body.
        run.hadFailure = true
        // At most one refused fetch per mailbox per run.
        run.skippedMailboxes.insert(target.mailboxID)
        try await database.recordBodyRefused(target.messageID, setAsideUntil: coolDownEnd)
        return nil
      case .messageTooLarge:
        // The response carrying this body cannot be taken (see the type's documentation):
        // the same every time, so given up for good; on demand still tries it.
        run.hadFailure = true
        try await database.recordBodyUnavailable(target.messageID, reason: error.kind.rawValue)
        return nil
      case .permanent, .unsupported:
        // The server broke the session (a protocol violation), or lacks something the request
        // needs: perhaps not about this body; an attempt against it. A server lacking
        // something fails every body: the run ends.
        run.hadFailure = true
        try await recordAttemptFailed(target)
        if error.kind == .unsupported {
          await closeSession()
          return .failed(error)
        }
        return nil
      case .messageNotFound:
        if let uid = target.storedUID {
          try await database.removeMessage(target.messageID, in: target.mailboxID, uid: uid)
        }
        return nil
      case .mailboxReset:
        try await database.resetMailbox(target.mailboxID)
        run.skippedMailboxes.insert(target.mailboxID)
        return nil
      case .mailboxNotFound:
        run.skippedMailboxes.insert(target.mailboxID)
        return nil
      case .invalidRequest:
        context.reportBug("the engine used a session wrongly while downloading a body: \(issue)")
        await closeSession()
        return .stopped(nil)
      case .authenticationRejected, .credentialsMissing, .secureConnectionFailed:
        return await holdForBodies(error, namedBefore)
      }
    } catch {
      return reportStorage(error)
    }
  }

  /// Handles a failure to open a session for the download: never about a body.
  private func handleSessionFailure(_ error: MailProviderError, _ namedBefore: UInt64) async
    -> BodyDownloadEnd
  {
    await closeSession()
    switch error.kind {
    case .transient, .cancelled:
      return .failed(error)
    case .authenticationRejected, .credentialsMissing, .secureConnectionFailed:
      return await holdForBodies(error, namedBefore)
    default:
      // Settings or a server that cannot work now: the next pass reports it.
      return .stopped(error)
    }
  }

  /// A sign-in failure during the download: held as a pass holds it.
  private func holdForBodies(_ error: MailProviderError, _ namedBefore: UInt64) async
    -> BodyDownloadEnd
  {
    await closeSession()
    let issue = SyncIssue(error)
    guard hold(issue, namedSince: namedBefore) else { return .stopped(error) }
    hub.update(id) { status in
      status.activity = .needsAttention(issue)
      status.nextSync = nil
    }
    return .held(error)
  }

  /// Counts a failed attempt at a body; after the policy's attempts, it is set aside for the
  /// cool-down.
  private func recordAttemptFailed(_ target: BodyTarget) async throws {
    let until = context.clock.now.addingTimeInterval(context.policy.bodyCoolDown.timeInterval)
    try await database.recordBodyAttemptFailed(
      target.messageID, limit: context.policy.bodyAttemptLimit, setAsideUntil: until)
  }

  /// Downloads one body into the store, chunk by chunk, and records it.
  ///
  /// - Parameters:
  ///   - opened: Whether the body is being opened (an on-demand fetch).
  ///   - progress: Called with the number of bytes received after each chunk.
  /// - Throws: ``BodyRowGone`` when the message was deleted meanwhile;
  ///   ``BodyDownloadFailure`` for the provider's errors; the store's errors.
  func downloadBody(
    _ target: BodyTarget, on session: any MailProviderSession, into bodies: BodyStore,
    opened: Bool, progress: ((Int64) -> Void)?
  ) async throws -> MessageBody {
    // The store queues only messages with a UID, and an on-demand fetch of one without is
    // refused before (`SyncEngine.body(of:progress:)`).
    guard let validity = target.uidValidity, let uid = target.uid else {
      throw BodyDownloadFailure(
        error: MailProviderError(
          .permanent, "the message has no UID in its mailbox", sessionEnded: false),
        received: 0)
    }
    var writer = try bodies.beginWrite(target.messageID, of: target.accountID)
    do {
      try await session.fetchBody(
        in: target.mailboxPath, validity: MailboxValidity(uidValidity: validity), uid: uid
      ) { stream in
        for try await chunk in stream {
          try Task.checkCancellation()
          try writer.append(chunk)
          progress?(writer.byteCount)
        }
      }
      try Task.checkCancellation()
    } catch {
      bodies.discard(writer, crashed: error is SimulatedCrash)
      if let error = error as? MailProviderError {
        throw BodyDownloadFailure(error: error, received: writer.byteCount)
      }
      throw error
    }
    guard let body = try await bodies.commit(writer, at: context.clock.now, opened: opened) else {
      throw BodyRowGone()
    }
    return body
  }

  // MARK: Status

  /// Reads the account's body counts from the store and publishes them.
  @discardableResult
  func publishBodyCounts(downloading: Bool) async throws -> BodyCounts {
    let counts = try await database.bodyCounts(
      of: id, window: bodyWindow(at: context.clock.now))
    publish(counts, downloading: downloading)
    return counts
  }

  private func publish(_ counts: BodyCounts, downloading: Bool, completed: Bool = false) {
    hub.update(id) { status in
      status.bodies.isDownloading = downloading
      status.bodies.queuedCount = counts.queued
      status.bodies.queuedBytes = counts.queuedBytes
      status.bodies.downloadedCount = counts.downloaded
      status.bodies.downloadedBytes = counts.downloadedBytes
      status.bodies.skippedLargeCount = counts.large
      status.bodies.failedCount = counts.failed
      if completed { status.bodies.completedRuns += 1 }
    }
  }

  /// Reports a local storage failure in the status.
  ///
  /// - Returns: How the download ends: tried again later, or stopped when the bodies directory
  ///   cannot be used as it is.
  @discardableResult
  func reportStorage(_ error: any Error) -> BodyDownloadEnd {
    let issue = BodyFetchError.storage(error)
    hub.update(id) { $0.bodies.storageIssue = issue }
    if let fileError = error as? BodyFileError,
      fileError.problem == .notOurs || fileError.problem == .unsafePath
    {
      return .stopped(error)
    }
    return .failed(error)
  }
}

/// How a run of the background download ended.
enum BodyDownloadEnd {
  /// The queue is empty (bodies that failed in the run were left for a later run).
  case finished
  /// It gave way: to a pass, an on-demand fetch, or cancellation.
  case interrupted
  /// A failure ended it: tried again after the backoff (``AccountSyncer/bodyRetryAt``).
  case failed(any Error)
  /// Stopped until the next pass.
  case stopped((any Error)?)
  /// The account is held (a rejected sign-in).
  case held(MailProviderError)

  var isFinished: Bool {
    if case .finished = self { return true }
    return false
  }

  /// The failure that ended it, if any.
  var error: (any Error)? {
    switch self {
    case .finished, .interrupted: nil
    case .failed(let error): error
    case .stopped(let error): error
    case .held(let error): error
    }
  }
}

/// The provider failed while a body was downloaded, after `received` bytes of it had arrived.
struct BodyDownloadFailure: Error {
  var error: MailProviderError
  var received: Int64
}

/// The message was deleted from the store while its body was downloaded.
struct BodyRowGone: Error {}

extension SyncPolicy {
  /// Which bodies the background download wants at `now` for an account with `retention`.
  package func bodyWindow(for retention: BodyRetention, at now: Date) -> BodyWindow {
    let notBefore: Date?
    switch retention {
    case .days(let days): notBefore = now.addingTimeInterval(-Double(max(days, 1)) * 86_400)
    case .keepEverything: notBefore = nil
    }
    return BodyWindow(notBefore: notBefore, sizeLimit: max(backgroundBodySizeLimit, 0), now: now)
  }
}
