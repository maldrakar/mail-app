import Foundation
import MailModel
import MailProvider
import MailStore
import MailSync

/// Shared pieces of the commands that report message bodies (0015).
enum BodyText {
  /// A size for people: "512 bytes", "1.2 KB", "34.5 MB", "1.0 GB" (powers of 1000).
  static func size(_ bytes: Int64) -> String {
    if bytes < 1_000 { return bytes == 1 ? "1 byte" : "\(max(bytes, 0)) bytes" }
    var value = Double(bytes) / 1_000
    for unit in ["KB", "MB", "GB", "TB"] {
      if value < 999.95 || unit == "TB" {
        return String(format: "%.1f", value) + " " + unit
      }
      value /= 1_000
    }
    return "\(bytes) bytes"
  }

  /// "90 days", "1 day" or "all".
  static func retention(_ retention: BodyRetention) -> String {
    switch retention {
    case .days(let days): days == 1 ? "1 day" : "\(days) days"
    case .keepEverything: "all"
    }
  }

  /// "12 (3.4 MB)": a count of bodies and their size.
  static func count(_ count: Int, bytes: Int64) -> String {
    "\(count) (\(size(bytes)))"
  }
}

extension JSONOutput {
  /// Where an account's message bodies stand in the store (``MailEngine/bodyDownloadStatus(of:)``).
  struct Bodies: Encodable, Equatable {
    /// Still to download in the background (inside the retention period).
    var queued: Int
    var queuedBytes: Int64
    /// Stored on the device.
    var downloaded: Int
    var downloadedBytes: Int64
    /// Inside the retention period but left for on demand because they are large.
    var skippedLarge: Int
    /// Inside the retention period but no longer tried by the background download (refused
    /// by the server, or set aside after repeated failures).
    var failed: Int

    init(_ status: BodyDownloadStatus) {
      queued = status.queuedCount
      queuedBytes = status.queuedBytes
      downloaded = status.downloadedCount
      downloadedBytes = status.downloadedBytes
      skippedLarge = status.skippedLargeCount
      failed = status.failedCount
    }
  }

  /// The bodies stored for one mailbox.
  struct StoredBodies: Encodable {
    var downloaded: Int
    var downloadedBytes: Int64

    init(_ totals: StoredBodyTotals?) {
      downloaded = totals?.count ?? 0
      downloadedBytes = totals?.bytes ?? 0
    }
  }

  /// The retention period in days, or `nil` when every body is kept.
  static func retentionDays(_ retention: BodyRetention) -> Int? {
    switch retention {
    case .days(let days): days
    case .keepEverything: nil
    }
  }
}

extension CLIError {
  /// A failure to return a message's body, explained for the message's `account`.
  static func body(
    _ error: BodyFetchError, account: Account, store: ObservedCredentialStore
  ) -> CLIError {
    let server = "\(account.incoming.host):\(account.incoming.port)"
    let detail = error.issue?.detail ?? error.detail ?? ""
    switch error.kind {
    case .notConfigured:
      return CLIError(.failed, "Message bodies are not stored in this data directory.")
    case .accountUnknown:
      return CLIError(.notFound, "The message's account no longer exists.")
    case .messageNotFound:
      guard error.issue != nil else {
        return CLIError(
          .notFound,
          "The message is no longer in the local store. List messages again with "
            + "`\(AppIdentity.name) messages`.")
      }
      return CLIError(
        .notFound,
        "The message no longer exists on \(server) (\(detail)); the next sync removes it from "
          + "the local copy.")
    case .notAvailableOffline where error.issue?.reason == .reportedByServer:
      // The server answered: the connection works, so no advice about it.
      return CLIError(
        .network,
        "The message is not on this device, and fetching it failed: \(server) was reached, but "
          + "\(detail). This may be temporary; try again later.")
    case .notAvailableOffline:
      return CLIError(
        .network,
        "The message is not on this device, and \(server) cannot be reached now (\(detail)). "
          + "Try again when the server can be reached.")
    case .needsAttention:
      guard let issue = error.issue else {
        return CLIError(
          .credentialsMissing,
          "\(account.emailAddress) needs attention before the message can be fetched; run "
            + "`\(AppIdentity.name) sync --account \(account.emailAddress)` to see why.")
      }
      return store.explain(issue, for: account)
    case .outOfSpace:
      return CLIError(
        .outOfSpace,
        "The message cannot be stored: the disk is full (\(detail)). Free some space and try "
          + "again.")
    case .storageFailed where error.storeBusy:
      return storeBusy("Message bodies could not be stored or read")
    case .storageFailed:
      return CLIError(
        .store, "The message could not be stored or read on this device: \(detail).")
    case .failed:
      return CLIError(.server, "\(server) did not send the message: \(detail).")
    }
  }
}
