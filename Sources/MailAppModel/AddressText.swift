import Foundation
import MailModel

/// A To, Cc or Bcc field of the compose window.
public enum AddressField: String, Hashable, Sendable, CaseIterable {
  case to
  case cc
  case bcc

  /// The field's label.
  public var title: String {
    switch self {
    case .to: "To"
    case .cc: "Cc"
    case .bcc: "Bcc"
    }
  }
}

/// The addresses of an address field as the user types them: separated by commas, semicolons
/// or line breaks, each `name@example.com`, `Name <name@example.com>` or
/// `"Last, First" <name@example.com>`.
///
/// Parsing keeps every piece, an address or not, so that a draft saved half written gives the
/// user's text back (a draft may hold anything, 0027); ``invalid`` names the pieces that are not
/// addresses, which Send refuses.
public struct AddressText: Hashable, Sendable {
  /// Every piece of the text, in order: an address, or text that is not one (in ``invalid``).
  public let addresses: [EmailAddress]
  /// The pieces that are not email addresses, as typed.
  public let invalid: [String]

  /// Parses `text`.
  public init(_ text: String) {
    var addresses: [EmailAddress] = []
    var invalid: [String] = []
    for piece in Self.pieces(text) {
      for address in Self.addresses(in: piece) {
        addresses.append(address)
        if !Self.isAddress(address.address) { invalid.append(Self.format(address)) }
      }
    }
    self.addresses = addresses
    self.invalid = invalid
  }

  /// What to show for the invalid pieces, or `nil` when there are none: "“bob” is not an email
  /// address."
  public var problem: String? {
    guard !invalid.isEmpty else { return nil }
    let quoted = invalid.map { "“\($0)”" }
    if quoted.count == 1 { return "\(quoted[0]) is not an email address." }
    return "\(quoted.dropLast().joined(separator: ", ")) and \(quoted[quoted.count - 1]) are not "
      + "email addresses."
  }

  /// The text of a list of addresses, as the field shows it: "Bob <bob@example.com>, carol@…".
  public static func text(_ addresses: [EmailAddress]) -> String {
    addresses.map(format).joined(separator: ", ")
  }

  /// One address as the field shows it; a name with characters that separate addresses is
  /// quoted.
  public static func format(_ address: EmailAddress) -> String {
    guard let name = address.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
      return address.address
    }
    let special = Set(",;<>@\"()[]:\\.")
    let shown =
      name.contains(where: { special.contains($0) })
      ? "\""
        + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(
          of: "\"", with: "\\\"") + "\""
      : name
    return "\(shown) <\(address.address)>"
  }

  /// Whether `text` is an addr-spec as people type them: one `@` with text on both sides, no
  /// white space, no characters that separate or enclose addresses.
  static func isAddress(_ text: String) -> Bool {
    let parts = text.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
    let forbidden = Set("<>()[],;:\"\\")
    return !text.contains(where: { $0.isWhitespace || forbidden.contains($0) })
      && !parts[1].hasPrefix(".") && !parts[1].hasSuffix(".")
  }

  /// The text split at commas, semicolons and line breaks outside quotes and angle brackets,
  /// each piece without the white space at its ends; empty pieces are left out.
  static func pieces(_ text: String) -> [String] {
    var pieces: [String] = []
    var current = ""
    var quoted = false
    var escaped = false
    var angle = false
    for character in text {
      if escaped {
        current.append(character)
        escaped = false
        continue
      }
      switch character {
      case "\\" where quoted:
        escaped = true
        current.append(character)
      case "\"":
        quoted.toggle()
        current.append(character)
      case "<" where !quoted:
        angle = true
        current.append(character)
      case ">" where !quoted:
        angle = false
        current.append(character)
      case ",", ";", "\n", "\r", "\r\n":
        if quoted || angle {
          current.append(character)
        } else {
          pieces.append(current)
          current = ""
        }
      default:
        current.append(character)
      }
    }
    pieces.append(current)
    return pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
  }

  /// The addresses of one piece: `Name <address>`, `<address>`, or a bare address; several
  /// bare addresses separated by spaces only are taken one by one.
  static func addresses(in piece: String) -> [EmailAddress] {
    if let open = piece.lastIndex(of: "<"), piece.hasSuffix(">"), !isInQuotes(open, piece) {
      let address = piece[piece.index(after: open)..<piece.index(before: piece.endIndex)]
        .trimmingCharacters(in: .whitespaces)
      let name = unquoted(piece[..<open].trimmingCharacters(in: .whitespaces))
      return [EmailAddress(name: name.isEmpty ? nil : name, address: address)]
    }
    let words = piece.split(whereSeparator: \.isWhitespace).map(String.init)
    if words.count > 1, words.allSatisfy(isAddress) {
      return words.map { EmailAddress(address: $0) }
    }
    return [EmailAddress(address: piece)]
  }

  private static func isInQuotes(_ index: String.Index, _ text: String) -> Bool {
    var quoted = false
    var escaped = false
    for position in text.indices {
      if position == index { return quoted }
      let character = text[position]
      if escaped {
        escaped = false
      } else if character == "\\" && quoted {
        escaped = true
      } else if character == "\"" {
        quoted.toggle()
      }
    }
    return quoted
  }

  /// A name without its enclosing quotes and their escapes.
  private static func unquoted(_ name: String) -> String {
    guard name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") else { return name }
    var result = ""
    var escaped = false
    for character in name.dropFirst().dropLast() {
      if escaped {
        result.append(character)
        escaped = false
      } else if character == "\\" {
        escaped = true
      } else {
        result.append(character)
      }
    }
    return result
  }
}
