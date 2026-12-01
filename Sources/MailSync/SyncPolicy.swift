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
    let base = retryBaseDelay.timeInterval
    let exponent = Double(min(max(attempt, 1) - 1, 40))
    let nominal = min(base * pow(2, exponent), retryMaximumDelay.timeInterval)
    let fraction = min(max(random, 0), 1)
    return nominal * (1 - retryJitter * fraction)
  }
}
