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
/// trash and all mail last; newest first within each group, across its mailboxes. One body at a
/// time: the queue is the store itself (the next body is read from it each time), so it resumes
/// after any interruption without state of its own.
///
/// ## When
/// After a pass that went through the mailboxes, on that pass's session, until the queue is
/// empty. The pass is reported finished before (``AccountSyncStatus/finishedPasses``); the
/// download reports itself in ``AccountSyncStatus/bodies``. It gives way, between two bodies,
/// to the next pass when that is due or asked for (sync now, new settings), so new mail waits
/// for at most one body, and to on-demand fetches, until they are done.
///
/// ## Failures
/// - a failure that may pass (a dropped connection): the download waits with the usual backoff
///   and tries again; the body counts a failed attempt only if part of it had arrived, and after
///   ``SyncPolicy/bodyAttemptLimit`` of them it is set aside for ``SyncPolicy/bodyCoolDown``;
/// - the message is gone: it is deleted locally; the mailbox was reset: its local copy is
///   deleted (the next pass synchronises it again); the mailbox is gone: it is skipped until
///   the next pass lists the mailboxes again;
/// - the server refused the body (a permanent failure on a session that goes on, or the body
///   too large for the provider): the download stops trying that body for good (on demand still
///   tries); only failures about the body itself do that;
/// - the server broke the session with a protocol violation, or lacks something the request
///   needs: a failed attempt for the body (set aside after the policy's attempts, as above); for
///   the latter the download stops until the next pass;
/// - opening the session failed for any reason but a sign-in or the network: the download stops
///   until the next pass, and the body is left as it was;
/// - sign-in failures: held as a pass holds them (``AccountSyncer/hold(_:namedSince:)``);
/// - local storage (a full disk): reported in the status, and tried again with backoff.
///
/// Every failure that ends the session counts; after ``SyncPolicy/mailboxFailuresPerPassLimit``
/// of them the download stops until the next pass, so a server failing every body is not
/// reconnected to in a loop. A body whose download failed is not asked for again in the same
/// run, so one body never takes every attempt of a run.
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
    let notBefore: Date?
    switch account.bodyRetention {
    case .days(let days): notBefore = now.addingTimeInterval(-Double(max(days, 1)) * 86_400)
    case .keepEverything: notBefore = nil
    }
    return BodyWindow(
      notBefore: notBefore, sizeLimit: max(context.policy.backgroundBodySizeLimit, 0), now: now)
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

  /// Downloads queued bodies until the queue is empty, the next pass is due at `deadline` or
  /// asked for, an on-demand fetch waits, or a failure stops it.
  ///
  /// - Throws: Only `CancellationError` (or a simulated crash in tests).
  func downloadQueuedBodies(until deadline: Date?) async throws -> BodyDownloadEnd {
    guard let bodies = context.bodies else { return .finished }
    let namedBefore = namedRequests
    var skippedMailboxes = Set<MailboxID>()
    // Bodies whose download failed in this run: tried again, if at all, by a later run, so one
    // body never takes every session of a run.
    var skippedMessages = Set<MessageID>()
    var sessionsLost = 0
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
      if onDemandRunning > 0 {
        end = .interrupted
        break
      }
      let target: BodyTarget?
      do {
        target = try await database.bodyQueue(
          of: id, window: bodyWindow(at: context.clock.now),
          excludingMailboxes: skippedMailboxes, excludingMessages: skippedMessages, limit: 1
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
        skippedMessages.insert(target.messageID)
        if let decided = await handleBodyFailure(
          failure.error, received: failure.received, target, &skippedMailboxes, namedBefore,
          fetching: true)
        {
          end = decided
          break loop
        }
        if failure.error.sessionEnded {
          await closeSession()
          sessionsLost += 1
        }
        if sessionsLost >= sessionLimit {
          end = .stopped(nil)
          break loop
        }
      } catch let failure as AccountFailure where !Task.isCancelled {
        // Opening the session failed: nothing of the body arrived.
        end =
          await handleBodyFailure(
            failure.error, received: 0, target, &skippedMailboxes, namedBefore, fetching: false)
          ?? .stopped(failure.error)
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
    counts =
      (try? await database.bodyCounts(of: id, window: bodyWindow(at: context.clock.now)))
      ?? counts
    publish(counts, downloading: false, completed: end.isFinished)
    return end
  }

  /// Handles a provider failure of one body's download (see the type's documentation).
  ///
  /// - Parameters:
  ///   - received: The bytes of the body that had arrived.
  ///   - fetching: Whether the body was being fetched (`false`: opening the session failed, so
  ///     the failure says nothing about the body, which is left as it is).
  /// - Returns: How the download ends, or `nil` when it goes on with the next body.
  private func handleBodyFailure(
    _ error: MailProviderError, received: Int64, _ target: BodyTarget,
    _ skippedMailboxes: inout Set<MailboxID>, _ namedBefore: UInt64, fetching: Bool
  ) async -> BodyDownloadEnd? {
    let issue = SyncIssue(kind: error.kind, detail: error.detail)
    let aboutTheSession: Set<MailProviderError.Kind> = [
      .authenticationRejected, .credentialsMissing, .secureConnectionFailed, .transient,
      .cancelled, .invalidRequest,
    ]
    if !fetching && !aboutTheSession.contains(error.kind) {
      // The session could not be opened: nothing about the body.
      await closeSession()
      return .stopped(error)
    }
    do {
      switch error.kind {
      case .permanent where !error.sessionEnded, .messageTooLarge:
        // The server refused this message's body (the session is fine): asking again will not
        // change that. On demand still asks.
        try await database.recordBodyUnavailable(target.messageID, reason: error.kind.rawValue)
        return nil
      case .permanent, .unsupported:
        // The server broke the session (a protocol violation), or lacks something the request
        // needs: perhaps not about this body, so it counts as an attempt, and after the
        // policy's attempts the body is set aside for the cool-down, never given up for good.
        // A server lacking something fails every body: the download stops for the pass.
        try await recordAttemptFailed(target)
        if error.kind == .unsupported {
          await closeSession()
          return .stopped(error)
        }
        return nil
      case .messageNotFound:
        try await database.removeMessage(target.messageID)
        return nil
      case .mailboxReset:
        try await database.resetMailbox(target.mailboxID)
        skippedMailboxes.insert(target.mailboxID)
        return nil
      case .mailboxNotFound:
        skippedMailboxes.insert(target.mailboxID)
        return nil
      case .invalidRequest:
        context.reportBug("the engine used a session wrongly while downloading a body: \(issue)")
        await closeSession()
        return .stopped(nil)
      case .transient, .cancelled:
        await closeSession()
        // A connection that fails before the body starts (no network) says nothing about it.
        if received > 0 { try await recordAttemptFailed(target) }
        return .retryLater(error)
      case .authenticationRejected, .credentialsMissing, .secureConnectionFailed:
        await closeSession()
        guard hold(issue, namedSince: namedBefore) else { return .stopped(error) }
        hub.update(id) { status in
          status.activity = .needsAttention(issue)
          status.nextSync = nil
        }
        return .held(error)
      }
    } catch {
      return reportStorage(error)
    }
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
    guard let validity = target.uidValidity else {
      throw BodyDownloadFailure(
        error: MailProviderError(
          .permanent, "the message's mailbox was never synchronised", sessionEnded: false),
        received: 0)
    }
    var writer = try bodies.beginWrite(target.messageID, of: target.accountID)
    do {
      try await session.fetchBody(
        in: target.mailboxPath, validity: MailboxValidity(uidValidity: validity), uid: target.uid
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
    return .retryLater(error)
  }
}

/// How a run of the background download ended.
enum BodyDownloadEnd {
  /// The queue is empty.
  case finished
  /// It gave way: to a pass, an on-demand fetch, or cancellation.
  case interrupted
  /// A failure that may pass: tried again after a delay.
  case retryLater(any Error)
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
    case .retryLater(let error): error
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
