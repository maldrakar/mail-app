import Foundation
import MailModel
import MailProvider
import MailStore

/// The background download of message bodies (0015), run at the end of every pass.
///
/// ## What is downloaded
/// The bodies of the account's messages received inside its retention period (every message
/// when it keeps everything), that are not stored yet, whose header declares at most
/// ``SyncPolicy/backgroundBodySizeLimit`` bytes (larger ones are left for on demand), and that
/// the download has not given up on. The inbox comes first, then the other mailboxes, and junk,
/// trash and all mail last; newest first within each group, across its mailboxes. One body at a
/// time, on the pass's session: the queue is the store itself (the next body is read from it
/// each time), so it resumes after any interruption without state of its own.
///
/// ## Not starving the header sync
/// Between two bodies the download stops when the next pass is due (the periodic interval, or
/// the retry delay of an incomplete pass, counted from the end of the header sync) or when one
/// was asked for (sync now, new settings). The loop then starts that pass at once, and the
/// download goes on after its header sync. So new mail waits for at most one body.
///
/// While on-demand fetches run, the download pauses between two bodies.
///
/// ## Failures
/// As in the header sync, by kind:
/// - transient (a dropped connection): the pass ends incomplete and the account retries with
///   the usual backoff; the body counts a failed attempt, and after
///   ``SyncPolicy/bodyAttemptLimit`` of them the download stops trying it;
/// - the message is gone: it is deleted locally; the mailbox was reset: its local copy is
///   deleted (the next pass synchronises it again); the mailbox is gone: it is skipped until
///   the next pass lists the mailboxes again;
/// - refused (permanent, unsupported): the download stops trying that body (on demand still
///   tries);
/// - sign-in failures: the account's usual handling.
///
/// Every failure that ends the session counts; after ``SyncPolicy/mailboxFailuresPerPassLimit``
/// of them the download stops until the next pass, so a server failing every body is not
/// reconnected to in a loop.
///
/// ## Eviction
/// Before downloading, bodies of messages now outside the retention period are evicted, except
/// those opened in the last ``SyncPolicy/openedBodyGracePeriod``; headers stay.
extension AccountSyncer {
  /// Which bodies the background download wants at `now`.
  func bodyWindow(at now: Date) -> BodyWindow {
    let notBefore: Date?
    switch account.bodyRetention {
    case .days(let days): notBefore = now.addingTimeInterval(-Double(max(days, 1)) * 86_400)
    case .keepEverything: notBefore = nil
    }
    return BodyWindow(
      notBefore: notBefore, sizeLimit: max(context.policy.backgroundBodySizeLimit, 0))
  }

  /// The body part of a pass: reconciles files and records once per run, evicts, deletes the
  /// files listed for deletion, then downloads until the queue is empty or the next pass is due.
  ///
  /// - Parameter incomplete: Whether the header sync of this pass failed for some mailbox (the
  ///   next pass is then due after a retry delay instead of the periodic interval).
  func downloadBodies(incomplete: Bool) async throws {
    guard let bodies = context.bodies else { return }
    let finished = passState.headersFinished ?? context.clock.now
    let interval =
      incomplete
      ? context.policy.retryDelay(attempt: retryAttempt + 1, random: context.random())
      : context.policy.periodicInterval.timeInterval
    let due = finished.addingTimeInterval(interval)
    if !bodiesReconciled {
      try await bodies.reconcile(account: id)
      bodiesReconciled = true
    }
    try await evictBodies()
    try await bodies.collectGarbage(account: id)
    try await downloadQueuedBodies(bodies, until: due)
  }

  /// Evicts the bodies outside the retention period (see the type's documentation).
  func evictBodies() async throws {
    let now = context.clock.now
    guard let notBefore = bodyWindow(at: now).notBefore else { return }
    let openedSince = now.addingTimeInterval(-context.policy.openedBodyGracePeriod.timeInterval)
    try await database.evictBodies(
      of: id, receivedBefore: notBefore, keepingOpenedSince: openedSince)
  }

  private func downloadQueuedBodies(_ bodies: BodyStore, until due: Date) async throws {
    var skippedMailboxes = Set<MailboxID>()
    var sessionsLost = 0
    let sessionLimit = max(context.policy.mailboxFailuresPerPassLimit, 1)
    var counts = try await publishBodyCounts(downloading: true)
    do {
      while true {
        try Task.checkCancellation()
        if isRunning && (triggered || context.clock.now >= due) {
          passState.bodiesReachedDeadline = true
          break
        }
        if onDemandRunning > 0 {
          await pauseBodyDownload()
          continue
        }
        let window = bodyWindow(at: context.clock.now)
        guard
          let target = try await database.bodyQueue(
            of: id, window: window, excludingMailboxes: skippedMailboxes, limit: 1
          ).first
        else { break }
        do {
          let body = try await downloadBody(
            target, on: try await usableSession(), into: bodies, opened: false, progress: nil)
          counts.queued = max(counts.queued - 1, 0)
          counts.queuedBytes = max(counts.queuedBytes - (target.declaredSize ?? 0), 0)
          counts.downloaded += 1
          counts.downloadedBytes += body.size
          publish(counts, downloading: true)
        } catch is BodyRowGone {
          // Deleted while it was downloaded (its file is deleted too).
          counts = try await publishBodyCounts(downloading: true)
        } catch let error as MailProviderError where !Task.isCancelled {
          let stop = try await handleBodyFailure(error, target, &skippedMailboxes)
          if error.sessionEnded {
            await closeSession()
            sessionsLost += 1
          }
          counts = try await publishBodyCounts(downloading: true)
          if stop || sessionsLost >= sessionLimit { break }
        }
      }
    } catch {
      publish(counts, downloading: false)
      throw error
    }
    // Files of messages deleted meanwhile (gone from the server, a reset mailbox).
    try await bodies.collectGarbage(account: id)
    try await publishBodyCounts(downloading: false)
  }

  /// Handles a failure of one body's download (see the type's documentation).
  ///
  /// - Returns: Whether the download stops for this pass.
  private func handleBodyFailure(
    _ error: MailProviderError, _ target: BodyTarget, _ skippedMailboxes: inout Set<MailboxID>
  ) async throws -> Bool {
    let issue = SyncIssue(kind: error.kind, detail: error.detail)
    switch error.kind {
    case .messageNotFound:
      try await database.removeMessage(target.messageID)
      return false
    case .mailboxReset:
      try await database.resetMailbox(target.mailboxID)
      skippedMailboxes.insert(target.mailboxID)
      return false
    case .mailboxNotFound:
      skippedMailboxes.insert(target.mailboxID)
      return false
    case .permanent, .unsupported, .messageTooLarge:
      try await database.recordBodyUnavailable(target.messageID, reason: error.kind.rawValue)
      return false
    case .invalidRequest:
      context.reportBug("the engine used a session wrongly while downloading a body: \(issue)")
      await closeSession()
      return true
    case .transient, .cancelled:
      await closeSession()
      try await database.recordBodyAttemptFailed(
        target.messageID, limit: context.policy.bodyAttemptLimit)
      throw IncompletePass(error: error)
    case .authenticationRejected, .credentialsMissing, .secureConnectionFailed:
      throw AccountFailure(error: error)
    }
  }

  /// Downloads one body into the store, chunk by chunk, and records it.
  ///
  /// - Parameters:
  ///   - opened: Whether the body is being opened (an on-demand fetch).
  ///   - progress: Called with the number of bytes received after each chunk.
  /// - Throws: ``BodyRowGone`` when the message was deleted meanwhile; the provider's errors;
  ///   the store's errors.
  func downloadBody(
    _ target: BodyTarget, on session: any MailProviderSession, into bodies: BodyStore,
    opened: Bool, progress: ((Int64) -> Void)?
  ) async throws -> MessageBody {
    guard let validity = target.uidValidity else {
      throw MailProviderError(
        .permanent, "the message's mailbox was never synchronised", sessionEnded: false)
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
      if !(error is SimulatedCrash) { bodies.discard(writer) }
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

  private func publish(_ counts: BodyCounts, downloading: Bool) {
    hub.update(id) { status in
      status.bodies = BodyDownloadStatus(
        isDownloading: downloading, queuedCount: counts.queued, queuedBytes: counts.queuedBytes,
        downloadedCount: counts.downloaded, downloadedBytes: counts.downloadedBytes,
        skippedLargeCount: counts.large, failedCount: counts.failed)
    }
  }

  // MARK: Pausing for on-demand fetches

  /// Waits until no on-demand fetch runs, a pass is asked for, or the task is cancelled.
  private func pauseBodyDownload() async {
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if onDemandRunning == 0 || (isRunning && triggered) || Task.isCancelled {
          continuation.resume()
        } else {
          bodyPause = continuation
        }
      }
    } onCancel: {
      Task { await self.resumeBodyDownload() }
    }
  }

  /// Ends a pause of the background download, if there is one.
  func resumeBodyDownload() {
    guard let bodyPause else { return }
    self.bodyPause = nil
    bodyPause.resume()
  }
}

/// The message was deleted from the store while its body was downloaded.
struct BodyRowGone: Error {}
