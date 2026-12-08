import Foundation
import MailModel
import MailProvider
import MailStore
import MailTrace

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
  /// Marks passes and mailboxes (`sync.pass`, `sync.mailbox`).
  var tracer: any Tracer = NoTracer()
}

/// Synchronises one account: one task, one session at a time, independent of every other
/// account (0011).
///
/// The task runs passes over the account's mailboxes (see `AccountSyncer+Pass.swift`) and
/// decides, from the kind of failure, whether to retry with backoff, to wait until told to, or
/// to stop. Before each pass it sends the user's pending changes (see
/// `AccountSyncer+Operations.swift`), and a pass brings the headers up to date; between passes
/// the task sends changes as they are recorded and downloads message bodies in the background
/// (see `AccountSyncer+Bodies.swift`), then holds no connection.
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
    /// When the pass went through every mailbox (some may have failed); the background body
    /// download may follow.
    var headersFinished: Date?
    /// Set when a header fetch ran out of its recovery budget
    /// (``SyncPolicy/headerRecoveryLimit``) and its mailbox really advanced in this pass, just
    /// before the fetch fails the mailbox; reset before each mailbox. The mailbox advanced when
    /// more of its messages are stored than when the pass came to it (``mailboxStoredAtStart``)
    /// and the pass did not delete its local copy (``mailboxWasReset``): messages the pass
    /// deleted and stored again (a server that gives the mailbox a new validity every session,
    /// or reports stored messages as vanished and serves them again) are no progress. A pass
    /// whose every failure was such a fetch made progress through a flood of unreadable
    /// headers: the next pass comes after the base retry delay instead of a growing one, within
    /// ``SyncPolicy/headerRecoveryQuickRetriesPerDay``, so the flood is worked through at the
    /// budget's pace.
    var recoveryProgressed = false
    /// How many messages of the mailbox being synchronised were stored when the pass came to it.
    var mailboxStoredAtStart = 0
    /// Whether the pass deleted the local copy of the mailbox being synchronised (a new
    /// validity, or the server said to rebuild it).
    var mailboxWasReset = false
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
  /// When passes that made progress through unreadable headers were last followed after the
  /// base delay (``grantsQuickRetry()``), within the last 24 hours.
  var quickRetries: [Date] = []
  /// A failure that only the user can resolve and that a retry makes worse (see
  /// ``isHeldUntilNamed(_:)``): while set, no session is opened, across ``stop()`` and
  /// ``start()`` too, until the account is updated or synced by name.
  var heldIssue: SyncIssue?
  /// How many times the account was updated (with a retry) or synced by name. A pass that ends
  /// with a held failure holds it only when no such request arrived while it ran: a request
  /// that arrived meanwhile (new credentials while the old ones were being refused) is served
  /// by another pass, not lost.
  private(set) var namedRequests: UInt64 = 0

  // Waking the loop.
  private(set) var triggered = false
  private var explicitRequested = false
  private var wakeUp: CheckedContinuation<Void, Never>?
  private var waitGeneration: UInt64 = 0
  /// Whether a wait between passes was woken without a pass being asked for (``nudge()``).
  private var nudged = false
  /// The deadline of the wait the loop is in (while ``wakeUp`` is set), for tests.
  private var waitDeadline: Date?
  /// For tests: callers of ``waitUntilWaiting()``.
  private var waitObservers: [CheckedContinuation<Date?, Never>] = []

  // Message bodies (see `AccountSyncer+Bodies.swift`).
  /// Whether the account's body files were reconciled with the store since the task started.
  var bodiesReconciled = false
  /// Runs of the background download that failed in a row (see `AccountSyncer+Bodies.swift`):
  /// carried across passes, reset by a body downloaded or an explicit request.
  var bodyRetryAttempt = 0
  /// No background download before this, after a failed run.
  var bodyRetryAt: Date?
  /// For tests: callers waiting for a condition on the on-demand fetches.
  var onDemandObservers: [OnDemandObserver] = []
  /// On-demand fetches by message, with the callers waiting for them.
  var onDemand: [MessageID: OnDemandFetch] = [:]
  var onDemandGeneration: UInt64 = 0
  /// On-demand fetches running or waiting to run.
  var onDemandRunning = 0
  /// Runs on-demand fetches one at a time, on their own session.
  let onDemandQueue = LifecycleQueue()
  var onDemandSession: (any MailProviderSession)?

  // Sending the user's changes (see `AccountSyncer+Operations.swift`).
  /// Whether the queue is to be sent between passes: an action was recorded, a pass resolved a
  /// move, the check found actions of another process, or the last attempt failed and waits
  /// for ``operationRetryAt``.
  var operationsRequested = false
  /// Attempts to send the queue that failed in a row with a failure that may pass.
  var operationRetryAttempt = 0
  /// No attempt to send between passes before this, after a failed one.
  var operationRetryAt: Date?
  /// Why the last attempt to send failed, for the status.
  var operationIssue: SyncIssue?
  /// The queue as the last attempt to send left it (see ``queueSignature()``), to tell actions
  /// recorded since by another process.
  var lastQueueSignature: [Int64]?
  /// Whether the background download gives way to a send that is due (only while the loop
  /// waits after a successful pass).
  var operationsMayInterrupt = false
  /// The moves being resolved in the mailbox being synchronised, by target mailbox.
  var moveCandidates: [MailboxID: [MoveCandidate]] = [:]
  /// The UIDs of the mailbox being synchronised that are held back from the store: proven
  /// copies of moved messages whose source is still to be removed (they become the moved rows),
  /// and matches of moves in one step whose outcome the source is still to decide.
  var heldBack: [MailboxID: Set<UInt32>] = [:]
  /// For tests: called at each step of sending a move; a ``MailStore/SimulatedCrash`` it throws
  /// ends the run there as if the process had died.
  var operationHook: (@Sendable (OperationStep) throws -> Void)?
  /// For tests: called when a run of the queue has ended, before the run notes the queue it
  /// left (``lastQueueSignature``); another process may record actions at that moment.
  var queueRunHook: (@Sendable () async -> Void)?
  /// Whether an append of a Sent copy was completed since the copies' files were last collected
  /// (``collectSettledCopies()``).
  var appendsSettled = false

  // Sending the outbox (see `AccountSyncer+Outbox.swift`).
  /// Whether the outbox is to be sent soon: a message was queued, the user acted, or the check
  /// found a message to send.
  var outboxRequested = false
  /// Whether a run of the outbox is in flight: never two at once.
  var outboxRunning = false
  /// When the outbox is due next: the first waiting message's time, or a retry after the store
  /// failed; `nil` when nothing waits for time.
  var outboxWakeAt: Date?
  /// Runs of the outbox that failed in the local store in a row.
  var outboxRetryAttempt = 0
  /// Set when the user acted for the account (see ``userActedForOutbox()``).
  var outboxUserActed = false
  /// Orders the publications of the outbox (see ``publishOutbox()``).
  var outboxPublishGeneration: UInt64 = 0
  /// For tests: called after each saved step of an attempt to send; a
  /// ``MailStore/SimulatedCrash`` it throws ends the run there as if the process had died.
  var outboxHook: (@Sendable (OutboxStep) throws -> Void)?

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
  ///
  /// - Parameter sendingOnly: Whether the task only sends the queue (``runSendingOnly(_:)``),
  ///   for an account the engine does not sync, instead of syncing the account.
  func start(sendingOnly: Bool = false) {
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
      if sendingOnly {
        await self.runSendingOnly(generation)
      } else {
        await self.run(generation)
      }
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
      userActedForOutbox()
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
      userActedForOutbox()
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

  /// Holds the account for `issue` when its kind holds until the account is named
  /// (``isHeldUntilNamed(_:)``), unless the account was updated or synced by name since
  /// `snapshot` (a value of ``namedRequests`` taken before signing in): that request (new
  /// credentials while the old ones were being refused) is then served by another attempt, not
  /// undone. The one rule for every path that signs in: passes, the background body download
  /// and on-demand fetches.
  ///
  /// - Returns: Whether the account is held now.
  @discardableResult
  func hold(_ issue: SyncIssue, namedSince snapshot: UInt64) -> Bool {
    guard Self.isHeldUntilNamed(issue.kind), namedRequests == snapshot else { return false }
    heldIssue = issue
    return true
  }

  /// Runs one pass and closes its session, without the loop: for tests of the sync algorithm.
  /// With bodies, it also tidies the body files first and downloads the queue after, and throws
  /// what stopped that download.
  func syncOnce() async throws {
    passState = PassState()
    do {
      try await maintainBodies()
      try await sendOutbox()
      try await sendPendingOperations()
      try await pass()
      try await fileWaitingSentCopies()
      // Moves the pass resolved may have a step left (removing a copied source), and Sent
      // copies filed since may be appended.
      if operationsDue(at: context.clock.now) { try await sendPendingOperations() }
      await collectSettledCopies()
    } catch {
      await closeSession()
      throw Self.providerError(error)
    }
    let end: BodyDownloadEnd
    do {
      end = try await downloadQueuedBodies(until: nil, afterSuccessfulPass: true)
    } catch {
      await closeSession()
      throw error
    }
    await closeSession()
    if let error = end.error { throw Self.providerError(error) }
  }

  // MARK: The loop

  private func run(_ generation: UInt64) async {
    // A start is an explicit sync, except for a held failure.
    var explicit = true
    bodiesReconciled = false
    // The outbox is looked at once in any state of the account (a held sign-in included).
    outboxRequested = true
    loop: while !Task.isCancelled {
      if explicit {
        stoppedMailboxes = [:]
        // Asked for: neither the body download nor sending waits for its backoff.
        bodyRetryAttempt = 0
        bodyRetryAt = nil
        operationRetryAttempt = 0
        operationRetryAt = nil
      }
      // Local work only, so it is done whether the server can be reached or not.
      await tidyBodies()
      if let held = heldIssue {
        hub.update(id) { status in
          status.activity = .needsAttention(held)
          status.nextSync = nil
        }
        explicit = await waitBetweenPasses(until: nil, downloading: false)
        continue
      }
      var response: FailureResponse?
      let namedBeforePass = namedRequests
      do {
        passState = PassState()
        // Mail first (0026), then the user's changes (0020): a pass then shows them as the
        // server has them, Sent copies included.
        try await sendOutbox()
        try await sendPendingOperations()
        try await pass()
        // The pass may have found a Sent mailbox for copies that waited for one (a failure of
        // the store leaves them to the next look).
        try? await fileWaitingSentCopies()
        await collectSettledCopies()
      } catch {
        response = respond(to: error)
        // Progress through unreadable headers: the backoff does not grow (the base delay),
        // a bounded number of times a day.
        if (error as? IncompletePass)?.madeProgress == true && grantsQuickRetry() {
          retryAttempt = 0
        }
      }
      // A successful pass leaves its session to the body download.
      if response != nil || context.bodies == nil { await closeSession() }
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
        // A named request during the pass (it also triggered the loop) gets another pass.
        hold(issue, namedSince: namedBeforePass)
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
      // Bodies only after a pass that went through the mailboxes.
      explicit = await waitBetweenPasses(
        until: deadline, downloading: passState.headersFinished != nil,
        afterSuccessfulPass: response == nil)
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

  /// The task of an account the engine does not sync but sends for while it runs
  /// (``SyncEngine/sendWhileRunning(_:since:)``): no pass, no body download. It looks at the
  /// queue every ``SyncPolicy/pendingOperationCheckInterval`` and sends it when it holds
  /// operations the last look or send did not leave in it (actions another process recorded
  /// and left to this one), sends at once when asked to (``sendSoon()``), and tries again after
  /// the usual backoff after a failure that may pass. A failure to sign in that a retry makes
  /// worse (a rejected password) holds it, as in sync, until the account is updated; after any
  /// other failure to open a session that cannot pass by itself (credentials missing, a server
  /// that refuses), the queue is not tried again until it changes (a new action) or the account
  /// is updated. It holds no connection while it waits.
  private func runSendingOnly(_ generation: UInt64) async {
    outboxRequested = true
    while !Task.isCancelled {
      if consumeTrigger() {
        // Updated with new settings or credentials: what waits is tried at once.
        operationRetryAttempt = 0
        operationRetryAt = nil
        operationsRequested = true
        outboxRequested = true
      }
      let now = context.clock.now
      // The outbox needs no incoming session: sent whatever holds the queue.
      if outboxDue(at: now) {
        await sendOutboxBetweenPasses(syncingSent: false)
        continue
      }
      if heldIssue == nil && operationsDue(at: now) {
        _ = await sendBetweenPasses()
        await closeSession()
        continue
      }
      let checkAt = queueCheck(after: now)
      var wake = heldIssue == nil ? checkAt : nil
      if heldIssue == nil, operationsRequested, let retryAt = operationRetryAt {
        wake = min(wake ?? retryAt, retryAt)
      }
      if let outboxAt = outboxWakeAt { wake = min(wake ?? outboxAt, outboxAt) }
      await sleep(until: wake)
      if let checkAt, !triggered, context.clock.now >= checkAt {
        if heldIssue == nil { await checkForNewOperations() }
        await checkOutbox()
      }
    }
    await closeSession()
    // Ended (stopped): a later start begins a new task. A task started after a stop is not this
    // one.
    if generation == loopGeneration { loop = nil }
  }

  /// Whether a pass that made progress through unreadable headers
  /// (``IncompletePass/madeProgress``) is followed after the base delay: at most
  /// ``SyncPolicy/headerRecoveryQuickRetriesPerDay`` times in any 24 hours, counted whatever
  /// passes come in between (a pass that succeeds or makes no progress does not reset it, so
  /// no server can keep the account at the base delay by mixing them in). Beyond it, such a pass
  /// backs off as any failure that may pass.
  func grantsQuickRetry() -> Bool {
    let now = context.clock.now
    quickRetries.removeAll { now.timeIntervalSince($0) >= 24 * 60 * 60 }
    guard quickRetries.count < context.policy.headerRecoveryQuickRetriesPerDay else {
      return false
    }
    quickRetries.append(now)
    return true
  }

  /// What to do after a pass failed with `error`.
  ///
  /// Mailbox-level kinds are handled inside the pass; what reaches here concerns the account
  /// or the connection.
  func respond(to error: any Error) -> FailureResponse {
    if Task.isCancelled || error is CancellationError { return .cancelled }
    if let failure = error as? AccountFailure {
      return respond(to: failure.error, reason: failure.reason)
    }
    if let incomplete = error as? IncompletePass { return .retry(incomplete.issue) }
    if let failure = error as? DescribedFailure {
      return respond(to: failure.error, reason: failure.reason)
    }
    guard let error = error as? MailProviderError else {
      // The local store failed (a full disk, an I/O error, another process holding the
      // database for too long): retrying later may help.
      let local: SyncIssue.LocalFailure =
        StorageFailure.isBusy(error)
        ? .busy : StorageFailure.isOutOfSpace(error) ? .outOfSpace : .failed
      return .retry(
        SyncIssue(
          kind: .transient, detail: "the local store failed: \(error)", localFailure: local))
    }
    return respond(to: error, reason: nil)
  }

  /// What to do after a pass failed with the provider's `error`, reported with `reason` when
  /// the engine describes it better (``SyncIssue/reason``).
  private func respond(to error: MailProviderError, reason: SyncIssue.Reason?)
    -> FailureResponse
  {
    let issue = SyncIssue(error, reason: reason)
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

  /// Between two passes: sends the user's changes as they are recorded (after a successful
  /// pass only), downloads bodies in the background (with `downloading`), tidies the body files
  /// from time to time (every periodic interval, also while the account waits for the user),
  /// and returns at `deadline` (never when `nil`), on a trigger, or on cancellation. The
  /// download gives way to all three, and to a send that is due, between two bodies, and pauses
  /// while on-demand fetches run; a pass never waits for an on-demand fetch. After a failed run
  /// it waits for its backoff (``bodyRetryAt``), which outlasts this period.
  ///
  /// Sending waits for its own backoff (``operationRetryAt``) after a failure that may pass.
  /// While the account waits to retry a failed pass, or for the user, nothing is sent: the next
  /// pass sends first. After a successful pass the account also looks at its queue every
  /// ``SyncPolicy/pendingOperationCheckInterval`` for actions another process recorded.
  ///
  /// - Parameter afterSuccessfulPass: Whether the pass before this period succeeded: evidence
  ///   that the connection works, for counting failures against bodies. It is used by the first
  ///   run of the period only, so a pass counts at most one failure against each body.
  /// - Returns: Whether an explicit sync was requested.
  private func waitBetweenPasses(
    until deadline: Date?, downloading wanted: Bool, afterSuccessfulPass: Bool = false
  ) async -> Bool {
    var downloading = wanted && context.bodies != nil
    var passSucceeded = afterSuccessfulPass
    let sending = afterSuccessfulPass
    operationsMayInterrupt = sending
    defer { operationsMayInterrupt = false }
    var tidyAt: Date?
    while !Task.isCancelled && !triggered {
      let now = context.clock.now
      if let deadline, now >= deadline { break }
      // Mail is sent in any state of the account: it needs only the outgoing server.
      if outboxDue(at: now) {
        tidyAt = nil
        await sendOutboxBetweenPasses(syncingSent: sending)
        continue
      }
      if sending && operationsDue(at: now) {
        tidyAt = nil
        if await sendBetweenPasses() {
          await closeSession()
          return consumeTrigger()
        }
        continue
      }
      if downloading && onDemandRunning == 0 && bodyRetryAt.map({ now >= $0 }) ?? true {
        tidyAt = nil
        let end: BodyDownloadEnd
        do {
          end = try await downloadQueuedBodies(
            until: deadline, afterSuccessfulPass: passSucceeded)
          passSucceeded = false
        } catch {
          downloading = false
          continue
        }
        switch end {
        case .finished, .stopped:
          downloading = false
        case .interrupted, .failed:
          // Interrupted: goes on when it can. Failed: after its backoff (never a
          // reconnection loop); the next pass does not start it afresh.
          break
        case .held:
          await closeSession()
          return consumeTrigger()
        }
        continue
      }
      // No connection is held while waiting.
      await closeSession()
      var wake = deadline
      if downloading, let retryAt = bodyRetryAt { wake = min(wake ?? retryAt, retryAt) }
      if context.bodies != nil {
        let at = tidyAt ?? now.addingTimeInterval(context.policy.periodicInterval.timeInterval)
        tidyAt = at
        wake = min(wake ?? at, at)
      }
      // The queue of the user's changes is looked at only after a successful pass; the outbox
      // in any state (a message queued by another process goes without waiting for a pass).
      let checkAt = sending || context.bodies != nil ? queueCheck(after: now) : nil
      if let checkAt { wake = min(wake ?? checkAt, checkAt) }
      if sending, operationsRequested, let retryAt = operationRetryAt {
        wake = min(wake ?? retryAt, retryAt)
      }
      if let outboxAt = outboxWakeAt { wake = min(wake ?? outboxAt, outboxAt) }
      await sleep(until: wake)
      let woken = context.clock.now
      let checked = checkAt.map { woken >= $0 } ?? false
      if checked && !triggered {
        if sending { await checkForNewOperations() }
        await checkOutbox()
      }
      if let at = tidyAt, !triggered, woken >= at, deadline.map({ woken < $0 }) ?? true {
        await tidyBodies()
        tidyAt = nil
      } else if !checked {
        // Woken for another reason: the interval starts again, as it always did.
        tidyAt = nil
      }
    }
    await closeSession()
    return consumeTrigger()
  }

  /// Waits until `deadline` (forever when `nil`), a trigger, a nudge (``nudge()``), or
  /// cancellation.
  private func sleep(until deadline: Date?) async {
    defer { nudged = false }
    guard !triggered && !nudged && !Task.isCancelled else { return }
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
        if triggered || nudged || Task.isCancelled {
          continuation.resume()
        } else {
          wakeUp = continuation
          waitDeadline = deadline
          let observers = waitObservers
          waitObservers = []
          for observer in observers { observer.resume(returning: deadline) }
        }
      }
    } onCancel: {
      Task { await self.wake(generation) }
    }
    timer?.cancel()
  }

  /// For tests: returns once the loop waits between passes (at once when it does), with the
  /// deadline of that wait (`nil`: only a request ends it). Never returns while the loop does
  /// not run.
  func waitUntilWaiting() async -> Date? {
    if wakeUp != nil { return waitDeadline }
    return await withCheckedContinuation { waitObservers.append($0) }
  }

  /// Takes the trigger: returns whether an explicit sync was requested.
  private func consumeTrigger() -> Bool {
    let explicit = explicitRequested
    triggered = false
    explicitRequested = false
    return explicit
  }

  /// Sends the queue of the user's changes soon: at once while the loop waits after a
  /// successful pass (unless sending waits for its backoff), otherwise before the next pass.
  func sendSoon() {
    operationsRequested = true
    outboxRequested = true
    nudge()
  }

  /// As ``sendSoon()``, without waiting for the backoff.
  func sendNow() {
    operationRetryAttempt = 0
    operationRetryAt = nil
    sendSoon()
  }

  /// Wakes a wait between passes without asking for a pass: the background download may go on
  /// (an on-demand fetch ended), or the queue be sent.
  func nudge() {
    nudged = true
    if let wakeUp {
      self.wakeUp = nil
      wakeUp.resume()
    }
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
    if let failure = error as? DescribedFailure { return failure.error }
    return error
  }
}

/// A failure of the account as a whole (opening a session, signing in, listing the mailboxes),
/// whatever mailbox the pass was working on: it ends the pass.
struct AccountFailure: Error {
  var error: MailProviderError
  /// How the engine describes it, when it knows more than `error` says (``SyncIssue/reason``).
  var reason: SyncIssue.Reason?
}

/// A failure of one mailbox that the engine itself describes (``SyncIssue/reason``): handled as
/// `error` is (its kind decides), and reported with `reason`.
struct DescribedFailure: Error {
  var error: MailProviderError
  var reason: SyncIssue.Reason

  var issue: SyncIssue { SyncIssue(error, reason: reason) }
}

/// A pass that went through every mailbox, but could not bring some of them up to date because
/// of a failure that may pass (`error` is the first, reported as `issue`): the account retries
/// after a backoff delay.
struct IncompletePass: Error {
  var error: MailProviderError
  var issue: SyncIssue
  /// Whether every mailbox that failed did so only because a header fetch ran out of its
  /// recovery budget while the mailbox advanced (``AccountSyncer/PassState/recoveryProgressed``):
  /// the account then retries after the base delay, without growing the backoff, within
  /// ``SyncPolicy/headerRecoveryQuickRetriesPerDay``.
  var madeProgress = false
}
