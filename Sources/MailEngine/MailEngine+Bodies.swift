import Foundation
import MailModel
import MailStore
import MailSync

/// Message bodies (0015): the last days of mail (a per-account setting, 90 by default, or
/// everything) download in the background after each sync; older bodies, and large ones, are
/// fetched when opened. Bodies are files next to the database, given as ``MessageBody`` values
/// to read without loading them into memory.
extension MailEngine {
  /// The raw content (RFC 5322) of a stored message: at once when it is on the device,
  /// otherwise fetched from the server now (ahead of the background download), stored, and
  /// returned. Works whether sync runs or not.
  ///
  /// Callers asking for the same body share one download. Cancelling the call stops waiting;
  /// the download stops when no caller waits any more.
  ///
  /// - Parameters:
  ///   - message: The message.
  ///   - progress: Called as the body arrives, when it is fetched.
  /// - Throws: ``MailSync/BodyFetchError``: without a connection to the server,
  ///   ``MailSync/BodyFetchError/Kind/notAvailableOffline`` at once; or `CancellationError`.
  public func body(
    of message: MessageID, progress: (@Sendable (BodyProgress) -> Void)? = nil
  ) async throws -> MessageBody {
    do {
      return try await sync.body(of: message, progress: progress)
    } catch let error as BodyFetchError where error.kind == .accountUnknown {
      // Not started yet: the account is known once its row is, as ``start()`` would make it.
      do {
        try await lifecycle.run {
          guard let record = try await database.bodyRecord(of: message) else { return }
          let id = record.target.accountID
          guard !(await sync.accountIDs.contains(id)),
            let account = try await database.account(id)
          else { return }
          await sync.add(account)
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw BodyFetchError.storage(error)
      }
      return try await sync.body(of: message, progress: progress)
    }
  }

  /// Where an account's message bodies stand in the store right now, counted as the background
  /// download counts them (with this engine's policy and the account's retention period): the
  /// bodies still to download, those stored, those left for on demand because they are large,
  /// and those the download stopped trying. Reads the store only, so it works whether this
  /// engine syncs or not, and in a process that does not sync.
  ///
  /// Only the counts are filled in: ``MailSync/BodyDownloadStatus/isDownloading``,
  /// ``MailSync/BodyDownloadStatus/completedRuns`` and ``MailSync/BodyDownloadStatus/storageIssue``
  /// describe a running download and are left at their defaults; ``status`` has them.
  ///
  /// - Throws: ``MailStore/MailStoreError/accountNotFound(_:)`` for an unknown account.
  public func bodyDownloadStatus(of account: AccountID) async throws -> BodyDownloadStatus {
    guard let stored = try await database.account(account) else {
      throw MailStoreError.accountNotFound(account)
    }
    let counts = try await sync.bodyCounts(of: stored)
    return BodyDownloadStatus(
      queuedCount: counts.queued, queuedBytes: counts.queuedBytes,
      downloadedCount: counts.downloaded, downloadedBytes: counts.downloadedBytes,
      skippedLargeCount: counts.large, failedCount: counts.failed)
  }

  /// Changes how long an account's message bodies are kept, and applies it soon: a longer
  /// period downloads more in the background, a shorter one deletes the bodies outside it
  /// (headers stay; bodies opened recently are kept for a while, see
  /// ``MailSync/SyncPolicy/openedBodyGracePeriod``).
  ///
  /// Failures that wait for the user (a rejected password) keep waiting.
  ///
  /// - Throws: ``MailStore/MailStoreError/accountNotFound(_:)`` for an unknown account.
  public func setBodyRetention(_ retention: BodyRetention, for account: AccountID) async throws {
    try await lifecycle.run {
      try await database.setBodyRetention(retention, for: account)
      guard let updated = try await database.account(account) else {
        throw MailStoreError.accountNotFound(account)
      }
      await sync.apply(updated)
    }
  }
}
