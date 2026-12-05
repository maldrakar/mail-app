import Foundation
import GRDB
import MailModel

/// A sender's address as the remote-image opt-in (0009) keys it: the same for every account
/// (0011) and, later, every device (0010).
///
/// Only a plain address is a sender: `local@domain`, one `@`, at most 320 bytes. White space
/// around it and one pair of angle brackets around that are removed; anything else that is not
/// part of a plain address makes it no sender, rather than being repaired: white space,
/// control characters, Unicode format characters (bidirectional controls, zero-width
/// characters, which could make a settings list show one address as another), `< > " ( ) [ ]
/// \ , ; :` (so no quoted local part, comment or domain literal), an empty local part or
/// domain, or a domain with an empty label. The domain is put in lower case and loses its
/// trailing dots; the whole address is in Unicode's composed form (NFC). The local part keeps
/// its case: RFC 5321 lets a server tell `Alice` from `alice`, so they are different senders
/// here, which errs towards blocking. A domain written in Unicode and the same one in its
/// ASCII form (`xn--`) are different senders too.
///
/// Normalising is idempotent: the address of a sender gives the same sender again.
public struct SenderAddress: Hashable, Sendable, Comparable, CustomStringConvertible {
  /// The normalised address, `local@domain`.
  public let address: String

  /// The longest address accepted, in UTF-8 bytes: a local part of 64, `@`, a domain of 255.
  public static let maximumBytes = 320

  /// The normalised form of `address`, or `nil` when it is not a plain address (see above).
  public init?(_ address: String) {
    var text = Substring(address.trimmingCharacters(in: .whitespacesAndNewlines))
    if text.count >= 2, text.hasPrefix("<"), text.hasSuffix(">") {
      text = Substring(text.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines))
    }
    guard text.utf8.count <= Self.maximumBytes,
      !text.unicodeScalars.contains(where: Self.isRejected)
    else { return nil }
    let parts = text.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return nil }
    let local = parts[0]
    var domain = parts[1].lowercased()
    while domain.hasSuffix(".") { domain.removeLast() }
    let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
    guard !local.isEmpty, !domain.isEmpty, !labels.contains(where: \.isEmpty) else { return nil }
    // Lower case and canonical composition can make an address longer (`İ` becomes `i̇`): the
    // limit holds for what is kept, too.
    let normalised = (local + "@" + domain).precomposedStringWithCanonicalMapping
    guard normalised.utf8.count <= Self.maximumBytes else { return nil }
    self.address = normalised
  }

  /// A stored address, as it was stored (it was normalised when stored).
  init(stored address: String) {
    self.address = address
  }

  private static func isRejected(_ scalar: Unicode.Scalar) -> Bool {
    if "<>\"()[]\\,;:".unicodeScalars.contains(scalar) { return true }
    switch scalar.properties.generalCategory {
    case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .surrogate,
      .unassigned, .privateUse:
      return true
    default:
      return scalar.properties.isWhitespace
    }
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
        .map(SenderAddress.init(stored:))
    }
  }
}
