import Foundation

/// The tunable values of the sync engine.
public struct SyncPolicy: Hashable, Sendable {
  /// The number of message headers fetched and stored together (at least 1). Each batch is one
  /// transaction in the store, so the store is usable while a long first sync runs.
  public var batchSize: Int
  /// The wait before the first retry after a failure that may pass (a dropped connection, a
  /// server that is down). Each further consecutive failure doubles it, up to
  /// ``retryMaximumDelay``.
  public var retryBaseDelay: Duration
  /// The longest wait between retries. Retries go on at this interval for as long as the
  /// failure lasts.
  public var retryMaximumDelay: Duration
  /// How much of a retry delay is randomised, from 0 (none) to 0.9: the delay is reduced by up
  /// to this fraction, so accounts that failed together do not retry in lockstep. A delay is
  /// never shorter than `1 - retryJitter` of its nominal value.
  public var retryJitter: Double
  /// The time between the end of a successful sync of an account and the start of the next.
  public var periodicInterval: Duration
  /// How many mailboxes in a row may fail with a transient error (a dropped connection, a
  /// timeout) before a pass ends. A transient failure in one mailbox lets the pass go on with
  /// the next mailbox on a new session; this many in a row means the connection fails, not a
  /// mailbox, and the account retries after a backoff delay. Values below 1 count as 1.
  public var consecutiveMailboxFailureLimit = 3
  /// How many mailboxes may fail with a transient error in one pass, in a row or not, before
  /// the pass ends. Each such failure costs a new session for the next mailbox, so this caps
  /// the sessions one pass opens (for example against a server that refuses every other
  /// mailbox); the account then retries after a backoff delay. Values below 1 count as 1.
  public var mailboxFailuresPerPassLimit = 5
  /// How many errors about one message's header (``MailProvider/MailProviderError/Kind/messageTooLarge``:
  /// a header too large for the provider's limits, or one it cannot read, which any sender can
  /// cause) one fetch of new or missing headers in a mailbox recovers from. Each such error ends
  /// the session, so this caps the sessions they cost: a server that sends unreadable data for
  /// every message costs at most this many, plus one, per fetch. Beyond it, the messages named
  /// so far are stored with minimal headers and the mailbox fails for this pass with a transient
  /// error; the next pass goes on from what is stored. Such a fetch stores at least one more
  /// message when the culprit's minimal header can be read (not when the server sends
  /// unreadable data even for that). When the pass went through every mailbox, and every
  /// mailbox that failed did so this way while it advanced (more of its messages stored than
  /// when the pass came to it, its local copy not deleted in the pass), the next pass comes
  /// after ``retryBaseDelay`` without growing the backoff, so a flood of such headers is worked
  /// through at this many per pass; at most ``headerRecoveryQuickRetriesPerDay`` times in 24
  /// hours. Any other such pass backs off as any failure that may pass: one where a mailbox
  /// stored nothing more, failed otherwise, or was rebuilt, and one that
  /// ``consecutiveMailboxFailureLimit`` or ``mailboxFailuresPerPassLimit`` ended early. Values
  /// below 2 count as 2: an error that does not name its message (a server may send the
  /// oversized data before the UID) is followed by an attempt in batches of one, which names
  /// it, and that attempt must fit in the budget, or a pass would store nothing and every pass
  /// fail at the same batch.
  public var headerRecoveryLimit = 20
  /// How many passes, in any 24 hours, that made progress through unreadable headers (see
  /// ``headerRecoveryLimit``) are followed after ``retryBaseDelay`` rather than a growing
  /// delay. Passes in between, successful or not, do not reset the count, so no server keeps
  /// an account at the base delay for long, whatever it sends; beyond it such passes back off
  /// as any failure that may pass. 200 by default: with the default budget of 20, a flood of
  /// 4,000 unreadable headers in a mailbox (2,000 when the server does not name them, each
  /// then costing two errors) is worked through in under an hour; a larger one goes on at the
  /// backed-off pace. Values below 0 count as 0.
  package var headerRecoveryQuickRetriesPerDay = 200
  /// The largest message, by the size its header declares, whose body the background download
  /// fetches (0015 leaves open whether large attachments follow the retention period; in stage
  /// 1 they do not). Larger bodies are fetched only on demand, and the status counts them
  /// (``BodyDownloadStatus/skippedLargeCount``). 25 MB by default.
  public var backgroundBodySizeLimit: Int64 = 25 * 1024 * 1024
  /// How long a body opened on demand is kept after it was last opened, even when its message
  /// is outside the account's retention period. 30 days by default.
  public var openedBodyGracePeriod: Duration = .seconds(30 * 24 * 60 * 60)
  /// How many failed attempts at a body the background download counts before it sets the body
  /// aside for ``bodyCoolDown``: the connection dropped after part of the body had arrived, the
  /// server broke the session (a protocol violation), or lacks something the request needs.
  /// Failures before the first byte count separately (``bodyNoByteFailureLimit``); a failure
  /// while opening a session never counts against a body. Values below 1 count as 1.
  public var bodyAttemptLimit = 3
  /// How many failures before the first byte of a body (the connection dropped, or the server
  /// stopped answering, before the body started) the background download counts against the
  /// body before it sets it aside for ``bodyCoolDown``. Such a failure counts only with evidence
  /// that the connection works: the pass just before the download succeeded (for the first
  /// run after it only), or another body was downloaded in the same run; in an outage nothing
  /// counts. Counted in a row, from zero again once the body is stored. Values below 1 count as
  /// 1.
  public var bodyNoByteFailureLimit = 5
  /// How long the background download leaves a body alone after ``bodyAttemptLimit`` failed
  /// attempts, after ``bodyNoByteFailureLimit`` failures before its first byte, or after the
  /// server refused it (perhaps for its mailbox) before it tries the body again; on demand still
  /// tries it at once. A body set aside counts in ``BodyDownloadStatus/failedCount``. 24 hours by
  /// default.
  public var bodyCoolDown: Duration = .seconds(24 * 60 * 60)
  /// The longest wait between runs of the background body download that made no progress (see
  /// ``bodyRetryDelay(attempt:random:)``). Longer than ``retryMaximumDelay``: such a run can
  /// open several sessions (up to ``mailboxFailuresPerPassLimit``), and a server that accepts
  /// sign-ins but fails every body would otherwise cost hundreds of them a day. Values below
  /// ``retryMaximumDelay`` count as it. 4 hours by default.
  package var bodyRetryMaximumDelay: Duration = .seconds(4 * 60 * 60)
  /// How often an account that waits for its next pass, after a successful one, looks at its
  /// queue of the user's changes for actions recorded by another process (the command-line
  /// client's `mark` while `sync --watch` runs), and sends them when it finds any. Looking is a
  /// read of the local store only: no connection is opened unless there is something new to
  /// send. Actions recorded through the engine itself (``SyncEngine/record(_:on:)``) are sent at
  /// once, whatever this is. `nil` turns the check off. 5 seconds by default.
  public var pendingOperationCheckInterval: Duration? = .seconds(5)
  /// How long a process that does not sync, and that recorded an action while another process
  /// holds the data directory's lock, waits for that lock before it leaves the action to the
  /// holder: another short send (the command-line client's) usually ends within it, and the
  /// action is then sent by this process. Waited for on the engine's clock. 2 seconds by
  /// default; zero leaves the action at once.
  public var sendLockWait: Duration = .seconds(2)
  /// The bound that returns a message to the user as a draft (0026): how many temporary
  /// refusals the server answered (``MailModel/SendFailure/countsTowardsBound``) it must have
  /// counted, together with ``returnAfterRefusalAge``. Failures without an answer (being
  /// offline) never count. Values below 1 count as 1. 6 by default.
  public var returnAfterRefusals = 6
  /// The other half of the bound (see ``returnAfterRefusals``): how long ago, on the engine's
  /// clock, the first counted refusal must be. A message is returned at the first counted
  /// refusal that meets both. 24 hours by default.
  public var returnAfterRefusalAge: Duration = .seconds(24 * 60 * 60)

  /// Creates a policy.
  public init(
    batchSize: Int = 500,
    retryBaseDelay: Duration = .seconds(5),
    retryMaximumDelay: Duration = .seconds(15 * 60),
    retryJitter: Double = 0.5,
    periodicInterval: Duration = .seconds(5 * 60)
  ) {
    self.batchSize = max(batchSize, 1)
    self.retryBaseDelay = max(retryBaseDelay, .milliseconds(1))
    self.retryMaximumDelay = max(retryMaximumDelay, self.retryBaseDelay)
    self.retryJitter = min(max(retryJitter, 0), 0.9)
    self.periodicInterval = max(periodicInterval, .milliseconds(1))
  }

  /// The wait before retry number `attempt` (1 for the first retry), in seconds.
  ///
  /// - Parameter random: A value in `0..<1` from the engine's random source; values outside
  ///   are clamped.
  public func retryDelay(attempt: Int, random: Double) -> TimeInterval {
    delay(attempt: attempt, random: random, maximum: retryMaximumDelay)
  }

  /// The wait before the background body download runs again after `attempt` runs in a row
  /// that made no progress: as ``retryDelay(attempt:random:)``, but up to
  /// ``bodyRetryMaximumDelay``.
  package func bodyRetryDelay(attempt: Int, random: Double) -> TimeInterval {
    delay(attempt: attempt, random: random, maximum: max(bodyRetryMaximumDelay, retryMaximumDelay))
  }

  private func delay(attempt: Int, random: Double, maximum: Duration) -> TimeInterval {
    let base = retryBaseDelay.timeInterval
    let exponent = Double(min(max(attempt, 1) - 1, 40))
    let nominal = min(base * pow(2, exponent), maximum.timeInterval)
    let fraction = min(max(random, 0), 1)
    return nominal * (1 - retryJitter * fraction)
  }
}
