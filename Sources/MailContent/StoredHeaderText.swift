import MailModel

/// Header text as the store keeps it, made readable with additional charsets.
///
/// Sync decodes a message's subject and display names when it stores its header, with the
/// built-in tables only (the IMAP module has no additional decoder). An encoded-word in another
/// charset (`=?ISO-2022-JP?B?...?=`, `=?Shift_JIS?Q?...?=`) is stored as written. These
/// functions decode such words when the header is shown, so messages synced before an
/// additional decoder existed read as well as new ones; words in a built-in charset are left
/// alone (they were decoded already, or are invalid).
///
/// Only a prefix of the text is decoded, at most ``subjectLimit`` or ``nameLimit`` UTF-8 bytes
/// cut at the last white space within them (an encoded-word holds no white space, so none is
/// cut in two); the rest is kept as written. A list row shows far less than the prefix gives,
/// and the work stays bounded however long the sender made the header. A single word longer
/// than the limit (RFC 2047 allows 75 bytes) is kept as written.
///
/// Decoding stored text can differ from decoding the raw header, as the reading view does, in
/// two ways that the stored text alone cannot tell apart:
/// - A word whose decoded text is itself an encoded-word in a charset the tables lack is
///   decoded twice: `=?utf-8?q?=3D=3FISO-2022-JP=3FB=3FGyRCN29MPiVGJTklSBsoQg=3D=3D=3F=3D?=`
///   was stored as the literal `=?ISO-2022-JP?B?GyRCN29MPiVGJTklSBsoQg==?=`, which these
///   functions turn into 件名テスト while the reading view shows the literal.
/// - White space between a word in a built-in charset and one in another charset is kept:
///   `=?utf-8?q?a?= =?ISO-2022-JP?B?...?=` reads `a件名テスト` from the raw header (adjacent
///   words join, RFC 2047 section 6.2), but was stored as `a =?ISO-2022-JP?B?...?=`, which
///   reads `a 件名テスト` here.
public enum StoredHeaderText {
  /// How many UTF-8 bytes of a subject are decoded: at least 1,000 characters (what a list
  /// row shows at most) in any encoding of the charsets that reach this, which take at most two
  /// bytes a character: Q-encoded, six bytes and some 1.4 times that with the words' delimiters.
  public static let subjectLimit = 12_288
  /// How many UTF-8 bytes of a display name are decoded: at least 200 characters, the most a
  /// list row shows of a name, by the same count as ``subjectLimit``.
  public static let nameLimit = 3_072

  /// `text` with the encoded-words in charsets the built-in tables lack decoded by
  /// `additionalCharsets` in its first `limit` UTF-8 bytes (cut at white space); `text` itself
  /// when there is none or no decoder.
  public static func decode(
    _ text: String, additionalCharsets: (any CharsetDecoder)?, limit: Int
  ) -> String {
    guard let additionalCharsets else { return text }
    let utf8 = text.utf8
    var end = utf8.endIndex
    if let limitIndex = utf8.index(utf8.startIndex, offsetBy: max(limit, 0), limitedBy: end),
      limitIndex != end
    {
      end = utf8[..<limitIndex].lastIndex(where: isWhiteSpace) ?? utf8.startIndex
    }
    let prefix = utf8[..<end]
    guard mayHoldEncodedWord(prefix) else { return text }
    let decoded = HeaderText.decodeRemainingWords(Array(prefix), additional: additionalCharsets)
    return end == utf8.endIndex ? decoded : decoded + text[end...]
  }

  /// `header` with its subject and the display names of its addresses decoded as
  /// ``decode(_:additionalCharsets:limit:)`` decodes them, with ``subjectLimit`` and
  /// ``nameLimit``.
  public static func decode(_ header: MessageHeader, additionalCharsets: (any CharsetDecoder)?)
    -> MessageHeader
  {
    guard let additionalCharsets else { return header }
    var header = header
    header.subject = header.subject.map {
      decode($0, additionalCharsets: additionalCharsets, limit: subjectLimit)
    }
    func names(_ addresses: [EmailAddress]) -> [EmailAddress] {
      addresses.map { address in
        var address = address
        address.name = address.name.map {
          decode($0, additionalCharsets: additionalCharsets, limit: nameLimit)
        }
        return address
      }
    }
    header.from = names(header.from)
    header.to = names(header.to)
    header.cc = names(header.cc)
    header.bcc = names(header.bcc)
    header.replyTo = names(header.replyTo)
    return header
  }

  private static func isWhiteSpace(_ byte: UInt8) -> Bool {
    byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r")
      || byte == UInt8(ascii: "\n")
  }

  /// Whether `bytes` contain `=?`, without which they hold no encoded-word.
  private static func mayHoldEncodedWord(_ bytes: Substring.UTF8View) -> Bool {
    var previous: UInt8 = 0
    for byte in bytes {
      if previous == UInt8(ascii: "="), byte == UInt8(ascii: "?") { return true }
      previous = byte
    }
    return false
  }
}
