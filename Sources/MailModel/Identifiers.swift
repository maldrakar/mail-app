import Foundation

/// The stable identifier of a mail account. It is generated once, when the account is added,
/// and stays the same on every device the account's settings reach.
public struct AccountID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
  /// The underlying UUID.
  public let rawValue: UUID

  /// Wraps an existing UUID.
  public init(rawValue: UUID) {
    self.rawValue = rawValue
  }

  /// Creates a new random identifier.
  public init() {
    self.rawValue = UUID()
  }

  public var description: String { rawValue.uuidString }
}

/// The local identifier of a mailbox (a folder or label) in the local store.
///
/// It is assigned by the store and never reused; it is not meaningful to a mail server.
public struct MailboxID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
  /// The underlying integer value.
  public let rawValue: Int64

  /// Wraps an integer value.
  public init(rawValue: Int64) {
    self.rawValue = rawValue
  }

  public var description: String { String(rawValue) }
}

/// The local identifier of a stored message in the local store.
///
/// It is assigned by the store and never reused. It is not the `Message-ID` header, which is
/// ``MessageHeader/messageIDHeader``.
public struct MessageID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
  /// The underlying integer value.
  public let rawValue: Int64

  /// Wraps an integer value.
  public init(rawValue: Int64) {
    self.rawValue = rawValue
  }

  public var description: String { String(rawValue) }
}
