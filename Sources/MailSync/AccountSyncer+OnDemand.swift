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

/// Why a message's body could not be returned.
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
    /// server is down or does not answer). Try again later.
    case notAvailableOffline
    /// The account needs the user: its credentials were rejected or are missing, or its
    /// server's certificate is not trusted (see ``issue``). Nothing is retried until the
    /// account is updated or synced by name.
    case needsAttention
    /// The server refused the request, or something else failed that retrying will not fix.
    case failed
  }

  /// What kind of failure it is.
  public var kind: Kind
  /// The provider's failure behind it, when there is one.
  public var issue: SyncIssue?

  /// Creates an error.
  public init(_ kind: Kind, issue: SyncIssue? = nil) {
    self.kind = kind
    self.issue = issue
  }

  public var description: String {
    guard let issue else { return kind.rawValue }
    return "\(kind.rawValue): \(issue)"
  }
}

/// One on-demand fetch, shared by every caller asking for the same body.
struct OnDemandFetch {
  var generation: UInt64
  var task: Task<Void, Never>?
  var waiters: [UInt64: CheckedContinuation<MessageBody, any Error>] = [:]
  var progress: [UInt64: @Sendable (BodyProgress) -> Void] = [:]
}

/// Bodies fetched on demand: a message opened whose body is not stored.
///
/// - A stored body is returned at once.
/// - Otherwise it is fetched now, on a session of its own, so it waits neither for the header
///   sync nor for the background download (which pauses until on-demand fetches are done).
///   On-demand fetches of an account run one at a time and share that session, which is
///   closed when none is left.
/// - Callers asking for the same body share one download; when every one of them was
///   cancelled, the download is cancelled too.
/// - Failures are returned as ``BodyFetchError``: with no connection, at once, as
///   ``BodyFetchError/Kind/notAvailableOffline``. A rejected sign-in holds the account as the
///   header sync does, so repeated opening never repeats a failed sign-in.
extension AccountSyncer {
  /// The body of `target`, fetched now when it is not stored.
  func body(of target: BodyTarget, progress: (@Sendable (BodyProgress) -> Void)?) async throws
    -> MessageBody
  {
    guard let bodies = context.bodies else { throw BodyFetchError(.notConfigured) }
    if let stored = try await bodies.storedBody(target.messageID, openedAt: context.clock.now) {
      return stored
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
    if onDemandRunning == 0 { resumeBodyDownload() }
    guard let fetch = onDemand[target.messageID], fetch.generation == generation else { return }
    onDemand[target.messageID] = nil
    for waiter in fetch.waiters.values { waiter.resume(with: result) }
  }

  private func fetchOnDemand(_ target: BodyTarget, _ generation: UInt64) async throws
    -> MessageBody
  {
    try Task.checkCancellation()
    guard let bodies = context.bodies else { throw BodyFetchError(.notConfigured) }
    // Stored meanwhile, by the background download or an earlier fetch.
    if let stored = try await bodies.storedBody(target.messageID, openedAt: context.clock.now) {
      return stored
    }
    if let held = heldIssue { throw BodyFetchError(.needsAttention, issue: held) }
    let message = target.messageID
    let expected = target.declaredSize
    do {
      let session = try await onDemandUsableSession()
      return try await downloadBody(target, on: session, into: bodies, opened: true) { received in
        self.reportProgress(
          message, generation, BodyProgress(receivedBytes: received, expectedBytes: expected))
      }
    } catch let error as MailProviderError {
      if error.sessionEnded { await closeOnDemandSession() }
      if Task.isCancelled { throw CancellationError() }
      throw try await onDemandError(error, target)
    } catch is BodyRowGone {
      throw BodyFetchError(.messageNotFound)
    }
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
  /// as the header sync does.
  private func onDemandError(_ error: MailProviderError, _ target: BodyTarget) async throws
    -> BodyFetchError
  {
    let issue = SyncIssue(kind: error.kind, detail: error.detail)
    switch error.kind {
    case .transient, .cancelled:
      return BodyFetchError(.notAvailableOffline, issue: issue)
    case .messageNotFound:
      try await database.removeMessage(target.messageID)
      return BodyFetchError(.messageNotFound, issue: issue)
    case .mailboxReset, .mailboxNotFound:
      // The next pass lists the mailboxes again and synchronises the mailbox from scratch.
      trigger(explicit: false)
      return BodyFetchError(.messageNotFound, issue: issue)
    case .authenticationRejected, .secureConnectionFailed:
      // Held as the header sync holds it: until the account is updated or synced by name.
      heldIssue = issue
      trigger(explicit: false)
      return BodyFetchError(.needsAttention, issue: issue)
    case .credentialsMissing:
      return BodyFetchError(.needsAttention, issue: issue)
    case .permanent, .unsupported, .messageTooLarge:
      return BodyFetchError(.failed, issue: issue)
    case .invalidRequest:
      context.reportBug("the engine used a session wrongly while fetching a body: \(issue)")
      return BodyFetchError(.failed, issue: issue)
    }
  }
}
