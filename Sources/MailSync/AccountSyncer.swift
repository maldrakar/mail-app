import Foundation
import MailModel
import MailProvider
import MailStore

/// Everything the engine's account syncers share.
struct SyncContext: Sendable {
  var database: MailDatabase
  var providerFactory: SyncEngine.ProviderFactory
  var clock: any SyncClock
  var random: @Sendable () -> Double
  var policy: SyncPolicy
  var hub: SyncStatusHub
  var reportBug: @Sendable (String) -> Void
}

/// Synchronises one account: one task, one session at a time, independent of every other
/// account (0011).
///
/// The task runs passes over the account's mailboxes (see `AccountSyncer+Pass.swift`) and
/// decides, from the kind of failure, whether to retry with backoff, to wait until told to, or
/// to stop. Between passes it holds no connection.
actor AccountSyncer {
  /// How the loop responds to a failed pass.
  enum FailureResponse: Equatable {
    /// The task was cancelled: stop.
    case cancelled
    /// The failure may pass: retry after a backoff delay.
    case retry(SyncIssue)
    /// The user must act: wait for an update or an explicit sync.
    case attention(SyncIssue)
  }

  /// Per-pass bookkeeping.
  struct PassState {
    /// Whether the mailbox list was read again during this pass.
    var relisted = false
    /// The paths of the mailboxes stored for the account after the last listing.
    var listed: Set<String> = []
  }

  let id: AccountID
  private(set) var account: Account
  var provider: any MailProvider
  let context: SyncContext

  private var loop: Task<Void, Never>?
  var session: (any MailProviderSession)?
  var passState = PassState()
  /// Mailboxes stopped until the account is updated or synced explicitly, by path.
  var stoppedMailboxes: [String: SyncIssue] = [:]
  /// The mailbox being synchronised and its progress, for the status.
  var progress: (path: String, stored: Int, total: Int)?
  private var retryAttempt = 0

  // Waking the loop.
  private var triggered = false
  private var explicitRequested = false
  private var wakeUp: CheckedContinuation<Void, Never>?
  private var waitGeneration: UInt64 = 0

  init(account: Account, context: SyncContext) {
    self.id = account.id
    self.account = account
    self.provider = context.providerFactory(account)
    self.context = context
    context.hub.update(account.id) { $0.activity = .stopped }
  }

  var database: MailDatabase { context.database }
  var hub: SyncStatusHub { context.hub }

  // MARK: Control

  /// Starts the account's task, unless it runs.
  func start() {
    guard loop == nil else { return }
    // A "sync now" asked for while stopped is served by the first pass.
    triggered = false
    explicitRequested = false
    loop = Task { await self.run() }
  }

  /// Stops the account's task and returns once it has ended. The store is left consistent:
  /// every write is a transaction, and the next start resumes from what it holds.
  func stop() async {
    guard let loop else { return }
    loop.cancel()
    await loop.value
    if self.loop == loop { self.loop = nil }
  }

  /// Uses new settings from the next session on, forgets every failure that waits for the
  /// user, and syncs now.
  func update(_ account: Account) {
    self.account = account
    provider = context.providerFactory(account)
    trigger(explicit: true)
  }

  /// Syncs now: cuts short a wait for the next periodic sync or retry, and retries what waits
  /// for the user (stopped mailboxes, "needs attention").
  func syncNow() {
    trigger(explicit: true)
  }

  /// Runs one pass and closes its session, without the loop: for tests of the sync algorithm.
  func syncOnce() async throws {
    passState = PassState()
    do {
      try await pass()
    } catch {
      await closeSession()
      throw error
    }
    await closeSession()
  }

  // MARK: The loop

  private func run() async {
    var explicit = true
    loop: while !Task.isCancelled {
      if explicit { stoppedMailboxes = [:] }
      var response: FailureResponse?
      do {
        passState = PassState()
        try await pass()
      } catch {
        response = respond(to: error)
      }
      await closeSession()
      progress = nil
      let now = context.clock.now
      let deadline: Date?
      switch response {
      case nil:
        retryAttempt = 0
        let next = now.addingTimeInterval(context.policy.periodicInterval.timeInterval)
        deadline = next
        hub.update(id) { status in
          status.activity = .idle
          status.lastSuccessfulSync = now
          status.nextSync = next
          status.finishedPasses += 1
        }
      case .cancelled:
        break loop
      case .retry(let issue):
        retryAttempt += 1
        let delay = context.policy.retryDelay(attempt: retryAttempt, random: context.random())
        let until = now.addingTimeInterval(delay)
        deadline = until
        hub.update(id) { status in
          status.activity = .waitingToRetry(until: until, issue: issue)
          status.nextSync = until
          status.finishedPasses += 1
        }
      case .attention(let issue):
        retryAttempt = 0
        deadline = nil
        hub.update(id) { status in
          status.activity = .needsAttention(issue)
          status.nextSync = nil
          status.finishedPasses += 1
        }
      }
      explicit = await waitForTrigger(until: deadline)
    }
    await closeSession()
    progress = nil
    hub.update(id) { status in
      status.activity = .stopped
      status.nextSync = nil
      for index in status.mailboxes.indices {
        if case .syncing = status.mailboxes[index].activity {
          status.mailboxes[index].activity = .idle
        }
      }
    }
    // Ended (stopped, or cancelled from within): a later start begins a new task.
    loop = nil
  }

  /// What to do after a pass failed with `error`.
  ///
  /// Mailbox-level kinds are handled inside the pass; what reaches here concerns the account
  /// or the connection.
  func respond(to error: any Error) -> FailureResponse {
    if Task.isCancelled || error is CancellationError { return .cancelled }
    guard let error = error as? MailProviderError else {
      // The local store failed (a full disk, an I/O error): retrying later may help.
      return .retry(SyncIssue(kind: .transient, detail: "the local store failed: \(error)"))
    }
    let issue = SyncIssue(kind: error.kind, detail: error.detail)
    switch error.kind {
    case .authenticationRejected, .credentialsMissing, .secureConnectionFailed:
      // Retrying with the same secret or certificate fails again, and providers lock
      // accounts after repeated failed sign-ins.
      return .attention(issue)
    case .unsupported, .permanent:
      return .attention(issue)
    case .invalidRequest:
      context.reportBug("the engine used a session wrongly: \(issue)")
      return .attention(issue)
    case .transient, .cancelled, .mailboxReset, .mailboxNotFound, .messageNotFound,
      .messageTooLarge:
      // `cancelled` without our task being cancelled, or a mailbox-level kind from an
      // account-level call: unexpected, so retried politely.
      return .retry(issue)
    }
  }

  // MARK: Waking

  /// Waits until `deadline` (forever when `nil`), a trigger or cancellation. Returns whether an
  /// explicit sync was requested.
  private func waitForTrigger(until deadline: Date?) async -> Bool {
    if !triggered && !Task.isCancelled {
      waitGeneration += 1
      let generation = waitGeneration
      let clock = context.clock
      let timer = deadline.map { deadline in
        Task {
          guard (try? await clock.sleep(until: deadline)) != nil else { return }
          self.wake(generation)
        }
      }
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          if triggered || Task.isCancelled {
            continuation.resume()
          } else {
            wakeUp = continuation
          }
        }
      } onCancel: {
        Task { await self.wake(generation) }
      }
      timer?.cancel()
    }
    let explicit = explicitRequested
    triggered = false
    explicitRequested = false
    return explicit
  }

  private func wake(_ generation: UInt64) {
    guard generation == waitGeneration, let wakeUp else { return }
    self.wakeUp = nil
    wakeUp.resume()
  }

  private func trigger(explicit: Bool) {
    triggered = true
    if explicit { explicitRequested = true }
    if let wakeUp {
      self.wakeUp = nil
      wakeUp.resume()
    }
  }

  // MARK: Sessions

  /// The pass's session: opened when first needed, and again when the previous one ended
  /// (one session is one connection's lifetime; reconnecting is the engine's job).
  func usableSession() async throws -> any MailProviderSession {
    if let session, session.isUsable { return session }
    await closeSession()
    try Task.checkCancellation()
    let opened = try await provider.openSession()
    session = opened
    return opened
  }

  func closeSession() async {
    guard let session else { return }
    self.session = nil
    await session.close()
  }
}
