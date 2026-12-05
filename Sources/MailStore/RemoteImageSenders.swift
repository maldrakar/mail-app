import Foundation
import GRDB
import MailModel

/// A sender's address as the remote-image opt-in (0009) keys it: the same for every account
/// (0011) and, later, every device (0010).
///
/// Normalised so that the ways one address is commonly written match: white space around it
/// and angle brackets removed, the domain (after the last `@`) in lower case, without a
/// trailing dot. The local part keeps its case: RFC 5321 lets a server tell `Alice` from
/// `alice`, so they are different senders here, which errs towards blocking. A domain written
/// in Unicode and the same one in its ASCII form (`xn--`) are different senders too.
public struct SenderAddress: Hashable, Sendable, Comparable, CustomStringConvertible {
  /// The normalised address, `local@domain`.
  public let address: String

  /// The normalised form of `address`, or `nil` when it is no address: no `@`, nothing before
  /// or after the last one, or a control character anywhere.
  public init?(_ address: String) {
    var text = Substring(address.trimmingCharacters(in: .whitespacesAndNewlines))
    if text.count >= 2, text.hasPrefix("<"), text.hasSuffix(">") {
      text = text.dropFirst().dropLast()
    }
    let isControl: (Unicode.Scalar) -> Bool = {
      $0.value < 0x20 || (0x7F...0x9F).contains($0.value)
    }
    guard !text.unicodeScalars.contains(where: isControl), let at = text.lastIndex(of: "@")
    else { return nil }
    let local = text[..<at]
    var domain = text[text.index(after: at)...].lowercased()
    if domain.hasSuffix(".") { domain.removeLast() }
    guard !local.isEmpty, !domain.isEmpty else { return nil }
    self.address = local + "@" + domain
  }

  /// The sender of a message with these From addresses: its only one. `nil` for none or
  /// several, so that such a message never matches an opt-in: which of several senders the
  /// user trusts cannot be told, and adding an address must not widen an opt-in.
  public init?(from addresses: [EmailAddress]) {
    guard addresses.count == 1 else { return nil }
    self.init(addresses[0].address)
  }

  public static func < (lhs: SenderAddress, rhs: SenderAddress) -> Bool {
    lhs.address < rhs.address
  }

  public var description: String { address }
}

/// The remote-image opt-in (0009): the senders whose messages may load remote images. A
/// setting of the user's, the same for every account.
extension MailDatabase {
  /// Whether the user allows remote images from `sender`.
  public func remoteImagesAllowed(from sender: SenderAddress) async throws -> Bool {
    try await writer.read { db in
      try Bool.fetchOne(
        db, sql: "SELECT 1 FROM remoteImageSender WHERE address = ?",
        arguments: [sender.address]) ?? false
    }
  }

  /// Allows, or stops allowing, remote images from `sender`. Allowing a sender already allowed
  /// keeps the date it was first allowed; stopping one not allowed does nothing.
  public func setRemoteImagesAllowed(
    _ allowed: Bool, from sender: SenderAddress, at date: Date = Date()
  ) async throws {
    try await writer.write { db in
      if allowed {
        try db.execute(
          sql: """
            INSERT INTO remoteImageSender (address, allowedAt) VALUES (?, ?)
            ON CONFLICT (address) DO NOTHING
            """,
          arguments: [sender.address, Int64((date.timeIntervalSince1970 * 1_000).rounded())])
      } else {
        try db.execute(
          sql: "DELETE FROM remoteImageSender WHERE address = ?", arguments: [sender.address])
      }
    }
  }

  /// The senders whose remote images the user allows, in the order of their addresses.
  public func remoteImageSenders() async throws -> [SenderAddress] {
    try await writer.read { db in
      try String.fetchAll(db, sql: "SELECT address FROM remoteImageSender ORDER BY address")
        .compactMap(SenderAddress.init)
    }
  }
}
