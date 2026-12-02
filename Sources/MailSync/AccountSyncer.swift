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
  /// Where message bodies are stored; `nil` when the engine keeps no bodies.
  var bodies: BodyStore?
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
    /// When the headers of every mailbox were brought up to date (the body download follows).
    var headersFinished: Date?
    /// Whether the body download ran until the next pass was due (or one was asked for), so
    /// the next pass starts without waiting.
    var bodiesReachedDeadline = false
  }

  let id: AccountID
  private(set) var account: Account
  var provider: any MailProvider
  let context: SyncContext

  private var loop: Task<Void, Never>?
  /// The loop ``stop()`` cancelled last, until it has ended. A loop started meanwhile waits for
  /// it, so two loops never run at once.
  private var ending: Task<Void, Never>?
  private var loopGeneration: UInt64 = 0
  var session: (any MailProviderSession)?
  var passState = PassState()
  /// Mailboxes stopped until the account is updated or synced explicitly, by path.
  var stoppedMailboxes: [String: SyncIssue] = [:]
  /// The mailbox being synchronised and its progress, for the status.
  var progress: (path: String, stored: Int, total: Int)?
  var retryAttempt = 0
  /// A failure that only the user can resolve and that a retry makes worse (see
  /// ``isHeldUntilNamed(_:)``): while set, no session is opened, across ``stop()`` and
  /// ``start()`` too, until the account is updated or synced by name.
  var heldIssue: SyncIssue?
  /// How many times the account was updated (with a retry) or synced by name. A pass that ends
  /// with a held failure holds it only when no such request arrived while it ran: a request
  /// that arrived meanwhile (new credentials while the old ones were being refused) is served
  /// by another pass, not lost.
  private var namedRequests: UInt64 = 0

  // Waking the loop.
  private(set) var triggered = false
  private var explicitRequested = false
  private var wakeUp: CheckedContinuation<Void, Never>?
  private var waitGeneration: UInt64 = 0

  // Message bodies (see `AccountSyncer+Bodies.swift`).
  /// Whether the account's body files were reconciled with the store since the task started.
  var bodiesReconciled = false
  /// The background download, paused while on-demand fetches run.
  var bodyPause: CheckedContinuation<Void, Never>?
  /// On-demand fetches by message, with the callers waiting for them.
  var onDemand: [MessageID: OnDemandFetch] = [:]
  var onDemandGeneration: UInt64 = 0
  /// On-demand fetches running or waiting to run.
  var onDemandRunning = 0
  /// Runs on-demand fetches one at a time, on their own session.
  let onDemandQueue = LifecycleQueue()
  var onDemandSession: (any MailProviderSession)?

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

  /// Whether the account's task runs (it was started and not stopped since).
  var isRunning: Bool { loop != nil }

  /// Starts the account's task, unless it runs.
  ///
  /// The last of ``start()`` and ``stop()`` wins: a start while a stop waits for the previous
  /// task to end begins a new task, which runs once the previous one has ended.
  func start() {
    guard loop == nil else { return }
    // A "sync now" asked for while stopped is served by the first pass.
    triggered = false
    explicitRequested = false
    loopGeneration += 1
    let generation = loopGeneration
    let previous = ending
    loop = Task {
      // A stopped task closes its session and reports "stopped" before this one begins.
      await previous?.value
      await self.run(generation)
    }
  }

  /// Stops the account's task and returns once it has ended (and any task stopped before it).
  /// The store is left consistent: every write is a transaction, and the next start resumes
  /// from what it holds.
  func stop() async {
    if let loop {
      self.loop = nil
      loop.cancel()
      ending = loop
    }
    await cancelOnDemandFetches()
    guard let ending else { return }
    await ending.value
    if self.ending == ending { self.ending = nil }
  }

  /// Uses new settings from the next session on.
  ///
  /// - Parameter retrying: Whether to forget every failure that waits for the user and sync
  ///   now (`true`), or only to use the settings from the next session the account opens anyway.
  func update(_ account: Account, retrying: Bool = true) {
    self.account = account
    provider = context.providerFactory(account)
    if retrying {
      heldIssue = nil
      namedRequests += 1
      trigger(explicit: true)
    }
  }

  /// Syncs now: cuts short a wait for the next periodic sync or retry, and retries what waits
  /// for the user (stopped mailboxes, "needs attention").
  ///
  /// - Parameter named: Whether the account was named (a sync of this account rather than of
  ///   every account). Only then is a held failure (``heldIssue``) retried.
  func syncNow(named: Bool) {
    if named {
      heldIssue = nil
      namedRequests += 1
    }
    trigger(explicit: true)
  }

  /// Runs a pass soon (the account's settings changed), without retrying what waits for the
  /// user.
  func requestPass() {
    trigger(explicit: false)
  }

  /// Whether a failure of this kind holds the account until it is updated or synced by name:
  /// retrying with the same secret or certificate fails again, and providers lock accounts after
  /// repeated failed sign-ins, so neither a start, nor a periodic pass, nor a sync of every
  /// account retries it.
  ///
  /// Missing credentials are not held: the secret may arrive from another device (iCloud
  /// Keychain, 0012) without any action of the user, and checking costs nothing on the server,
  /// because a provider reports them before it connects (see
  /// ``MailProvider/MailProvider/openSession()``). They are checked again on every start, sync
  /// and periodic pass (``isRecheckedPeriodically(_:)``).
  static func isHeldUntilNamed(_ kind: MailProviderError.Kind) -> Bool {
    switch kind {
    case .authenticationRejected, .secureConnectionFailed: true
    default: false
    }
  }

  /// Whether a failure that needs attention is nevertheless checked again at the periodic
  /// interval: missing credentials, which may arrive without the user acting.
  static func isRecheckedPeriodically(_ kind: MailProviderError.Kind) -> Bool {
    kind == .credentialsMissing
  }

  /// Runs one pass and closes its session, without the loop: for tests of the sync algorithm.
  func syncOnce() async throws {
    passState = PassState()
    do {
      try await pass()
    } catch {
      await closeSession()
      throw Self.providerError(error)
    }
    await closeSession()
  }

  // MARK: The loop

  private func run(_ generation: UInt64) async {
    // A start is an explicit sync, except for a held failure.
    var explicit = true
    bodiesReconciled = false
    loop: while !Task.isCancelled {
      if explicit { stoppedMailboxes = [:] }
      if let held = heldIssue {
        hub.update(id) { status in
          status.activity = .needsAttention(held)
          status.nextSync = nil
        }
        explicit = await waitForTrigger(until: nil)
        continue
      }
      var response: FailureResponse?
      let namedBeforePass = namedRequests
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
        // Counted from the end of the header sync: a long body download does not delay the
        // next header sync (it stops when that is due).
        let finished = passState.headersFinished ?? now
        let next = finished.addingTimeInterval(context.policy.periodicInterval.timeInterval)
        deadline = next
        hub.update(id) { status in
          status.activity = .idle
          status.lastSuccessfulSync = finished
          status.nextSync = next
          status.finishedPasses += 1
        }
      case .cancelled:
        break loop
      case .retry(let issue):
        retryAttempt += 1
        let delay = context.policy.retryDelay(attempt: retryAttempt, random: context.random())
        // The body download already waited out the delay.
        let until = passState.bodiesReachedDeadline ? now : now.addingTimeInterval(delay)
        deadline = until
        hub.update(id) { status in
          status.activity = .waitingToRetry(until: until, issue: issue)
          status.nextSync = until
          status.finishedPasses += 1
        }
      case .attention(let issue):
        retryAttempt = 0
        // A named request during the pass (it also triggered the loop) gets another pass.
        if Self.isHeldUntilNamed(issue.kind) && namedRequests == namedBeforePass {
          heldIssue = issue
        }
        let recheck =
          Self.isRecheckedPeriodically(issue.kind)
          ? now.addingTimeInterval(context.policy.periodicInterval.timeInterval) : nil
        deadline = recheck
        hub.update(id) { status in
          status.activity = .needsAttention(issue)
          status.nextSync = recheck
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
    // Ended (stopped, or cancelled from within): a later start begins a new task. A task
    // started after a stop is not this one.
    if generation == loopGeneration { loop = nil }
  }

  /// What to do after a pass failed with `error`.
  ///
  /// Mailbox-level kinds are handled inside the pass; what reaches here concerns the account
  /// or the connection.
  func respond(to error: any Error) -> FailureResponse {
    if Task.isCancelled || error is CancellationError { return .cancelled }
    if let failure = error as? AccountFailure { return respond(to: failure.error) }
    if let incomplete = error as? IncompletePass {
      return .retry(SyncIssue(kind: incomplete.error.kind, detail: incomplete.error.detail))
    }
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

  func trigger(explicit: Bool) {
    triggered = true
    if explicit { explicitRequested = true }
    if let wakeUp {
      self.wakeUp = nil
      wakeUp.resume()
    }
    // A background body download paused for an on-demand fetch gives way to the pass.
    resumeBodyDownload()
  }

  // MARK: Sessions

  /// The pass's session: opened when first needed, and again when the previous one ended
  /// (one session is one connection's lifetime; reconnecting is the engine's job).
  ///
  /// - Throws: ``AccountFailure`` when opening the session fails (connecting, signing in).
  func usableSession() async throws -> any MailProviderSession {
    if let session, session.isUsable { return session }
    await closeSession()
    try Task.checkCancellation()
    let opened: any MailProviderSession
    do {
      opened = try await provider.openSession()
    } catch let error as MailProviderError {
      throw AccountFailure(error: error)
    }
    session = opened
    return opened
  }

  func closeSession() async {
    guard let session else { return }
    self.session = nil
    await session.close()
  }

  /// The provider's error inside the engine's own wrappers, for callers outside the loop.
  static func providerError(_ error: any Error) -> any Error {
    if let failure = error as? AccountFailure { return failure.error }
    if let incomplete = error as? IncompletePass { return incomplete.error }
    return error
  }
}

/// A failure of the account as a whole (opening a session, signing in, listing the mailboxes),
/// whatever mailbox the pass was working on: it ends the pass.
struct AccountFailure: Error {
  var error: MailProviderError
}

/// A pass that went through every mailbox, but could not bring some of them up to date because
/// of a failure that may pass (`error` is the first): the account retries after a backoff
/// delay.
struct IncompletePass: Error {
  var error: MailProviderError
}
