import Foundation

/// The parts an HTML body refers to by Content-ID (RFC 2392): every `cid:` address in it, in an
/// attribute or in CSS, read in one pass in time linear in the HTML's length.
///
/// An address is compared as ``ReadableMessage/part(contentID:)`` compares it when the web view
/// asks for it: what follows `cid:`, with the HTML's character references decoded (as the web
/// view reads an attribute), percent-decoded, without one pair of angle brackets, in any case.
/// An address ends at white space, a quote, `<`, `>` or `)`. A reference this reading misses
/// leaves its part listed as an attachment (and still shown in place); one it finds by mistake
/// can only keep an image out of the attachments that the HTML seemed to show.
enum ContentReferences {
  /// The Content-IDs `html` refers to, in lower case, without angle brackets.
  static func contentIDs(in html: String) -> Set<String> {
    let bytes = Array(html.utf8)
    var found: Set<String> = []
    var index = 0
    while index + 4 <= bytes.count {
      guard lower(bytes[index]) == UInt8(ascii: "c"), lower(bytes[index + 1]) == UInt8(ascii: "i"),
        lower(bytes[index + 2]) == UInt8(ascii: "d"), bytes[index + 3] == UInt8(ascii: ":"),
        index == 0 || !isSchemeByte(bytes[index - 1])
      else {
        index += 1
        continue
      }
      index += 4
      var address: [UInt8] = []
      reading: while index < bytes.count {
        var byte = bytes[index]
        var next = index + 1
        if byte == UInt8(ascii: "&"), let (decoded, end) = reference(bytes, at: index) {
          byte = decoded
          next = end
        }
        switch byte {
        case 0x09, 0x0A, 0x0C, 0x0D, 0x20, UInt8(ascii: "\""), UInt8(ascii: "'"),
          UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: ")"):
          break reading
        default:
          address.append(byte)
          index = next
        }
      }
      if let id = normalized(String(decoding: address, as: UTF8.self)) { found.insert(id) }
    }
    return found
  }

  /// A `cid:` address's Content-ID as parts are matched: percent-decoded, without one pair of
  /// angle brackets, in lower case; `nil` when empty.
  static func normalized(_ address: String) -> String? {
    var id = address.removingPercentEncoding ?? address
    if id.hasPrefix("<"), id.hasSuffix(">"), id.count >= 2 {
      id = String(id.dropFirst().dropLast())
    }
    return id.isEmpty ? nil : id.lowercased()
  }

  private static func lower(_ byte: UInt8) -> UInt8 {
    (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
  }

  /// Whether `byte` can be part of a URL scheme: then `cid:` after it ends another word
  /// (`acid:`), not an address.
  private static func isSchemeByte(_ byte: UInt8) -> Bool {
    (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
      || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".")
  }

  private static let named: [String: UInt8] = [
    "amp": UInt8(ascii: "&"), "quot": UInt8(ascii: "\""), "apos": UInt8(ascii: "'"),
    "lt": UInt8(ascii: "<"), "gt": UInt8(ascii: ">"),
  ]

  /// The ASCII character a character reference at `start` (a `&`) stands for, and where it
  /// ends: `&amp;`, `&quot;`, `&apos;`, `&lt;`, `&gt;` and numeric references below 128 (what a
  /// sanitised attribute holds); `nil` for anything else, whose `&` is then read as it is.
  private static func reference(_ bytes: [UInt8], at start: Int) -> (UInt8, Int)? {
    var index = start + 1
    let limit = min(bytes.count, start + 10)
    while index < limit, bytes[index] != UInt8(ascii: ";") { index += 1 }
    guard index < limit, index > start + 1 else { return nil }
    let body = String(decoding: bytes[(start + 1)..<index], as: UTF8.self)
    if let byte = named[body] { return (byte, index + 1) }
    guard body.hasPrefix("#") else { return nil }
    let digits = body.dropFirst()
    let value =
      digits.first == "x" || digits.first == "X"
      ? UInt8(digits.dropFirst(), radix: 16) : UInt8(digits, radix: 10)
    guard let value, value > 0, value < 0x80 else { return nil }
    return (value, index + 1)
  }
}
