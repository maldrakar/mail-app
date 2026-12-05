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
/// One difference from decoding the raw header: a word that decoding produced (an encoded-word
/// whose text is itself an encoded-word in a charset the tables lack) is decoded again.
public enum StoredHeaderText {
  /// `text` with its encoded-words in charsets the built-in tables lack decoded by
  /// `additionalCharsets`; `text` itself when there is none or no decoder.
  public static func decode(_ text: String, additionalCharsets: (any CharsetDecoder)?) -> String {
    guard let additionalCharsets, mayHoldEncodedWord(text) else { return text }
    return HeaderText.decodeRemainingWords(Array(text.utf8), additional: additionalCharsets)
  }

  /// `header` with its subject and the display names of its addresses decoded as
  /// ``decode(_:additionalCharsets:)`` decodes them.
  public static func decode(_ header: MessageHeader, additionalCharsets: (any CharsetDecoder)?)
    -> MessageHeader
  {
    guard let additionalCharsets else { return header }
    var header = header
    header.subject = header.subject.map { decode($0, additionalCharsets: additionalCharsets) }
    func names(_ addresses: [EmailAddress]) -> [EmailAddress] {
      addresses.map { address in
        var address = address
        address.name = address.name.map { decode($0, additionalCharsets: additionalCharsets) }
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

  /// Whether `text` contains `=?`, without which it holds no encoded-word.
  private static func mayHoldEncodedWord(_ text: String) -> Bool {
    var previous: UInt8 = 0
    for byte in text.utf8 {
      if previous == UInt8(ascii: "="), byte == UInt8(ascii: "?") { return true }
      previous = byte
    }
    return false
  }
}
