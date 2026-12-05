import Foundation
import MailModel
import MailProvider
import MailStore

/// How far an on-demand body fetch has come.
public struct BodyProgress: Hashable, Sendable {
  /// The bytes received so far.
  public var receivedBytes: Int64
  /// The size the message's header declares, if known (the server's own count, which the
  /// body may not match exactly).
  public var expectedBytes: Int64?

  /// Creates a value.
  public init(receivedBytes: Int64, expectedBytes: Int64?) {
    self.receivedBytes = receivedBytes
    self.expectedBytes = expectedBytes
  }
}

/// Why a message's body could not be returned (or stored).
public struct BodyFetchError: Error, Hashable, Sendable, CustomStringConvertible {
  /// What kind of failure it is.
  public enum Kind: String, Hashable, Sendable, CaseIterable {
    /// The engine stores no bodies (it was created without a bodies directory).
    case notConfigured
    /// The engine does not sync the message's account.
    case accountUnknown
    /// The message is not stored, or no longer exists on the server (it is then deleted
    /// locally, or its mailbox is synchronised again).
    case messageNotFound
    /// The body is not on the device and the server cannot be reached now (no network, the
    /// server is down or does not answer), or the server answered with an error that may pass
    /// (``issue`` then has ``SyncIssue/Reason/reportedByServer``: the server was reached).
    /// Try again later.
    case notAvailableOffline
    /// The account needs the user: its credentials were rejected or are missing, or its
    /// server's certificate is not trusted (see ``issue``). Nothing is retried until the
    /// account is updated or synced by name.
    case needsAttention
    /// The device (or the user's quota) is full: the body cannot be stored. Free some space.
    case outOfSpace
    /// The body could not be stored or read on the device for another reason (see
    /// ``detail``): the bodies directory cannot be used, or the database failed.
    case storageFailed
    /// The server refused the request, or something else failed that retrying will not fix.
    case failed
  }

  /// What kind of failure it is.
  public var kind: Kind
  /// The provider's failure behind it, when there is one.
  public var issue: SyncIssue?
  /// What failed on the device, for ``Kind/outOfSpace`` and ``Kind/storageFailed`` (no mail
  /// content, no path).
  public var detail: String?
  /// With ``Kind/storageFailed``: whether the database stayed locked by another process for
  /// longer than ``MailStore/MailDatabase/busyTimeout``. Trying again later may work.
  public var storeBusy: Bool

  /// Creates an error.
  public init(
    _ kind: Kind, issue: SyncIssue? = nil, detail: String? = nil, storeBusy: Bool = false
  ) {
    self.kind = kind
    self.issue = issue
    self.detail = detail
    self.storeBusy = storeBusy
  }

  public var description: String {
    var text = kind.rawValue
    if let issue { text += ": \(issue)" }
    if let detail { text += ": \(detail)" }
    return text
  }

  /// The error for a local storage failure.
  package static func storage(_ error: any Error) -> BodyFetchError {
    BodyFetchError(
      StorageFailure.isOutOfSpace(error) ? .outOfSpace : .storageFailed,
      detail: StorageFailure.detail(error), storeBusy: StorageFailure.isBusy(error))
  }
}

/// One on-demand fetch, shared by every caller asking for the same body.
struct OnDemandFetch {
  var generation: UInt64
  var task: Task<Void, Never>?
  var waiters: [UInt64: CheckedContinuation<MessageBody, any Error>] = [:]
  var progress: [UInt64: @Sendable (BodyProgress) -> Void] = [:]
}

/// For tests: a caller waiting until a condition on the on-demand fetches holds.
struct OnDemandObserver {
  var check: @Sendable (isolated AccountSyncer) -> Bool
  var continuation: CheckedContinuation<Void, Never>
}

/// Bodies fetched on demand: a message opened whose body is not stored.
///
/// - A stored body is returned at once.
/// - Otherwise it is fetched now, on a session of its own, so it waits neither for a pass nor
///   for the background download (which pauses until on-demand fetches are done; a pass never
///   waits for them). On-demand fetches of an account run one at a time and share that session,
///   which is closed when none is left.
/// - Callers asking for the same body share one download; when every one of them was
///   cancelled, the download is cancelled too.
/// - A body downloaded on demand proves that bodies can be fetched: it resets the background
///   download's backoff, which then goes on as soon as no on-demand fetch runs.
/// - Every failure is returned as ``BodyFetchError``: with no connection, at once, as
///   ``BodyFetchError/Kind/notAvailableOffline``; a full device as
///   ``BodyFetchError/Kind/outOfSpace``. A rejected sign-in holds the account as a pass does
///   (``AccountSyncer/hold(_:namedSince:)``), and a held account is not signed in to at all, so
///   opening messages never repeats a failed sign-in.
extension AccountSyncer {
  /// The body of `target`, fetched now when it is not stored.
  ///
  /// - Throws: ``BodyFetchError``, or `CancellationError`.
  func body(of target: BodyTarget, progress: (@Sendable (BodyProgress) -> Void)?) async throws
    -> MessageBody
  {
    guard let bodies = context.bodies else { throw BodyFetchError(.notConfigured) }
    do {
      if let stored = try await bodies.storedBody(target.messageID, openedAt: context.clock.now) {
        return stored
      }
    } catch {
      throw BodyFetchError.storage(error)
    }
    if let held = heldIssue { throw BodyFetchError(.needsAttention, issue: held) }
    onDemandGeneration += 1
    let waiter = onDemandGeneration
    let message = target.messageID
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        if onDemand[message] == nil {
          onDemandGeneration += 1
          let generation = onDemandGeneration
          onDemand[message] = OnDemandFetch(generation: generation)
          onDemandRunning += 1
          onDemand[message]?.task = Task { await self.runOnDemandFetch(target, generation) }
        }
        onDemand[message]?.waiters[waiter] = continuation
        if let progress { onDemand[message]?.progress[waiter] = progress }
        onDemandChanged()
      }
    } onCancel: {
      Task { await self.leaveOnDemandFetch(message, waiter) }
    }
  }

  private func runOnDemandFetch(_ target: BodyTarget, _ generation: UInt64) async {
    let result: Result<MessageBody, any Error> = await onDemandQueue.run {
      let result: Result<MessageBody, any Error>
      do {
        result = .success(try await fetchOnDemand(target, generation))
      } catch {
        result = .failure(error)
      }
      if onDemandQueue.waitingCount == 0 { await closeOnDemandSession() }
      return result
    }
    onDemandRunning -= 1
    // The background download may go on.
    if onDemandRunning == 0 { nudge() }
    if let fetch = onDemand[target.messageID], fetch.generation == generation {
      onDemand[target.messageID] = nil
      for waiter in fetch.waiters.values { waiter.resume(with: result) }
    }
    onDemandChanged()
  }

  private func fetchOnDemand(_ target: BodyTarget, _ generation: UInt64) async throws
    -> MessageBody
  {
    try Task.checkCancellation()
    guard let bodies = context.bodies else { throw BodyFetchError(.notConfigured) }
    let message = target.messageID
    let expected = target.declaredSize
    // Taken before signing in: a named request after it wins over this attempt's failure.
    let namedBefore = namedRequests
    let providerError: MailProviderError
    do {
      // Stored meanwhile, by the background download or an earlier fetch.
      if let stored = try await bodies.storedBody(message, openedAt: context.clock.now) {
        return stored
      }
      if let held = heldIssue { throw BodyFetchError(.needsAttention, issue: held) }
      let session = try await onDemandUsableSession()
      let body = try await downloadBody(target, on: session, into: bodies, opened: true) {
        received in
        self.reportProgress(
          message, generation, BodyProgress(receivedBytes: received, expectedBytes: expected))
      }
      // A body came from the server: the path works, so the background download need not
      // wait out its backoff (it goes on once no on-demand fetch runs, ``nudge()``).
      bodyRetryAttempt = 0
      bodyRetryAt = nil
      return body
    } catch let error as BodyFetchError {
      throw error
    } catch let failure as BodyDownloadFailure {
      providerError = failure.error
    } catch let error as MailProviderError {
      providerError = error
    } catch is BodyRowGone {
      throw BodyFetchError(.messageNotFound)
    } catch {
      if Task.isCancelled || error is CancellationError { throw CancellationError() }
      if error is SimulatedCrash { throw error }
      throw BodyFetchError.storage(error)
    }
    if providerError.sessionEnded { await closeOnDemandSession() }
    if Task.isCancelled { throw CancellationError() }
    throw await onDemandError(providerError, target, namedBefore)
  }

  private func reportProgress(_ message: MessageID, _ generation: UInt64, _ value: BodyProgress) {
    guard let fetch = onDemand[message], fetch.generation == generation else { return }
    for handler in fetch.progress.values { handler(value) }
  }

  /// A caller stopped waiting (it was cancelled).
  private func leaveOnDemandFetch(_ message: MessageID, _ waiter: UInt64) {
    guard var fetch = onDemand[message],
      let continuation = fetch.waiters.removeValue(forKey: waiter)
    else { return }
    fetch.progress[waiter] = nil
    continuation.resume(throwing: CancellationError())
    if fetch.waiters.isEmpty {
      // Nobody waits any more: a later request starts a fetch of its own.
      onDemand[message] = nil
      fetch.task?.cancel()
    } else {
      onDemand[message] = fetch
    }
    onDemandChanged()
  }

  /// Cancels every on-demand fetch and returns once they have ended (the account stops).
  func cancelOnDemandFetches() async {
    let fetches = onDemand
    onDemand = [:]
    for fetch in fetches.values {
      for waiter in fetch.waiters.values { waiter.resume(throwing: CancellationError()) }
      fetch.task?.cancel()
    }
    for fetch in fetches.values { await fetch.task?.value }
    if onDemandRunning == 0 { await closeOnDemandSession() }
    onDemandChanged()
  }

  private func onDemandUsableSession() async throws -> any MailProviderSession {
    if let onDemandSession, onDemandSession.isUsable { return onDemandSession }
    await closeOnDemandSession()
    try Task.checkCancellation()
    let opened = try await provider.openSession()
    onDemandSession = opened
    return opened
  }

  private func closeOnDemandSession() async {
    guard let onDemandSession else { return }
    self.onDemandSession = nil
    await onDemandSession.close()
  }

  /// The error an on-demand fetch returns for a provider failure, after handling the failure
  /// as a pass does.
  private func onDemandError(
    _ error: MailProviderError, _ target: BodyTarget, _ namedBefore: UInt64
  ) async -> BodyFetchError {
    let issue = SyncIssue(error)
    switch error.kind {
    case .transient, .cancelled:
      return BodyFetchError(.notAvailableOffline, issue: issue)
    case .messageNotFound:
      if let uid = target.storedUID {
        _ = try? await database.removeMessage(target.messageID, in: target.mailboxID, uid: uid)
      }
      return BodyFetchError(.messageNotFound, issue: issue)
    case .mailboxReset, .mailboxNotFound:
      // The next pass lists the mailboxes again and synchronises the mailbox from scratch.
      trigger(explicit: false)
      return BodyFetchError(.messageNotFound, issue: issue)
    case .authenticationRejected, .secureConnectionFailed, .credentialsMissing:
      // Held as a pass holds it: until the account is updated or synced by name. The loop
      // shows it.
      if hold(issue, namedSince: namedBefore) { trigger(explicit: false) }
      return BodyFetchError(.needsAttention, issue: issue)
    case .permanent, .unsupported, .messageTooLarge:
      return BodyFetchError(.failed, issue: issue)
    case .invalidRequest:
      context.reportBug("the engine used a session wrongly while fetching a body: \(issue)")
      return BodyFetchError(.failed, issue: issue)
    }
  }

  // MARK: Tests

  /// Waits until `check` holds of the on-demand fetches (checked whenever they change).
  func waitForOnDemand(_ check: @escaping @Sendable (isolated AccountSyncer) -> Bool) async {
    if check(self) { return }
    await withCheckedContinuation { continuation in
      onDemandObservers.append(OnDemandObserver(check: check, continuation: continuation))
    }
  }

  private func onDemandChanged() {
    guard !onDemandObservers.isEmpty else { return }
    var waiting: [OnDemandObserver] = []
    for observer in onDemandObservers {
      if observer.check(self) {
        observer.continuation.resume()
      } else {
        waiting.append(observer)
      }
    }
    onDemandObservers = waiting
  }
}
