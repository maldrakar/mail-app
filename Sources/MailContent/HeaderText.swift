/// Decoding of raw header text as it arrives in an ENVELOPE: RFC 2047 encoded-words
/// (`=?charset?B|Q?text?=`), header folding, and the bytes in between.
///
/// The rules, chosen to match what real mail needs rather than the strictest reading of RFC 2047:
/// - Encoded-words are decoded wherever they appear, not only where RFC 2047 allows them (mailers
///   put them inside quoted display names and next to other text).
/// - Whitespace between two adjacent encoded-words is dropped when both are decoded. Adjacent
///   words in the same charset are joined as bytes before decoding, because mailers split one
///   multi-byte UTF-8 character across two words; when the joined bytes cannot be decoded, the
///   words stay raw with the whitespace between them.
/// - A word with an unknown charset, an unknown encoding, invalid Base64 or bytes that are invalid
///   in its charset is kept as its raw text; the rest of the value is still decoded. A charset is
///   known when the built-in tables (``Charset``) have it, or when `additional` decodes it.
/// - Raw bytes outside encoded-words are UTF-8 when valid, otherwise ISO-8859-1 (which maps every
///   byte, so nothing is lost).
package enum HeaderText {
  /// Decodes a raw header value. `additional` decodes the charsets the built-in tables lack.
  package static func decode(_ raw: [UInt8], additional: (any CharsetDecoder)? = nil) -> String {
    decode(unfolded: unfold(raw), additional: additional, builtIn: true)
  }

  /// Decodes the encoded-words that header text decoded with the built-in tables only kept as
  /// written because their charset is not built in (``StoredHeaderText``). Words in a built-in
  /// charset stay as they are: they were decoded already, or are invalid. Nothing is unfolded.
  package static func decodeRemainingWords(_ text: [UInt8], additional: any CharsetDecoder)
    -> String
  {
    decode(unfolded: text, additional: additional, builtIn: false)
  }

  /// Decodes unfolded header text; with `builtIn` off, only words in charsets the built-in
  /// tables lack are decoded (by `additional`).
  private static func decode(
    unfolded bytes: [UInt8], additional: (any CharsetDecoder)?, builtIn: Bool
  ) -> String {
    var output = ""
    var pendingText: [UInt8] = []  // raw bytes not yet appended
    // Adjacent words in one charset are collected here, appended in place (never copied), so
    // decoding stays linear however many words a header joins.
    var pendingWord: PendingWord?
    var whitespaceAfterWord: [UInt8] = []
    // Whether the last word flushed was decoded and only white space has come since.
    var previousWordDecoded = false
    var scan = TextScan()

    func flushWord() {
      guard let word = pendingWord else { return }
      pendingWord = nil
      let text = decodeWord(word.bytes, charset: word.charset, additional: additional)
      // The white space before the word goes only when it and the word before it were decoded.
      if text == nil || !word.followsDecodedWord {
        output += plainText(word.leadingWhitespace)
      }
      output += text ?? plainText(word.raw)
      previousWordDecoded = text != nil
    }
    func flushText() {
      if !pendingText.isEmpty {
        output += plainText(pendingText)
        pendingText.removeAll()
      }
    }

    var index = 0
    while index < bytes.count {
      if bytes[index] == UInt8(ascii: "="),
        let word = encodedWord(
          in: bytes, at: index, additional: additional, builtIn: builtIn, &scan)
      {
        flushText()
        if let decoded = word.decoded {
          if pendingWord?.charsetKey == word.charset.lowercased() {
            // Kept in the raw text, in case the joined words cannot be decoded.
            pendingWord?.raw.append(contentsOf: whitespaceAfterWord)
            pendingWord?.bytes.append(contentsOf: decoded)
            pendingWord?.raw.append(contentsOf: bytes[word.start..<word.end])
          } else {
            let followsWord = pendingWord != nil
            flushWord()
            pendingWord = PendingWord(
              charset: word.charset, charsetKey: word.charset.lowercased(), bytes: decoded,
              raw: Array(bytes[word.start..<word.end]), leadingWhitespace: whitespaceAfterWord,
              followsDecodedWord: followsWord && previousWordDecoded)
          }
          whitespaceAfterWord.removeAll()
        } else {
          flushWord()
          output += plainText(whitespaceAfterWord + bytes[word.start..<word.end])
          whitespaceAfterWord.removeAll()
          previousWordDecoded = false
        }
        index = word.end
        continue
      }
      let byte = bytes[index]
      if pendingWord != nil, byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") {
        whitespaceAfterWord.append(byte)
      } else {
        if pendingWord != nil {
          flushWord()
          pendingText.append(contentsOf: whitespaceAfterWord)
          whitespaceAfterWord.removeAll()
        }
        previousWordDecoded = false
        pendingText.append(byte)
      }
      index += 1
    }
    flushWord()
    pendingText.append(contentsOf: whitespaceAfterWord)
    flushText()
    return output
  }

  /// Adjacent encoded-words in one charset, joined.
  private struct PendingWord {
    var charset: String
    /// `charset` in lower case, for comparing.
    var charsetKey: String
    var bytes: [UInt8]
    /// The words as written, with the white space between them.
    var raw: [UInt8]
    /// The white space between the word before and this one.
    var leadingWhitespace: [UInt8] = []
    /// Whether the word before was decoded (so the white space goes if this one is too).
    var followsDecodedWord = false
  }

  /// Where the last search for an encoded-word's end stopped, so that a search starting inside
  /// the stretch it already covered jumps to the same stop instead of scanning the stretch
  /// again. Without it, text such as `=?a?q?x` repeated many times without a `?=` would be
  /// scanned from every `=?` to the end: quadratic in the header's length.
  private struct TextScan {
    /// The stretch `from..<stop` holds no `?=` and only bytes allowed in encoded text.
    var from = 0
    var stop = -1
  }

  /// Raw bytes outside encoded-words: UTF-8 when valid, otherwise ISO-8859-1.
  package static func plainText(_ bytes: [UInt8]) -> String {
    String(validating: bytes, as: UTF8.self) ?? Charset.latin1.decode(bytes) ?? ""
  }

  /// Removes header folding: CRLF (or a bare LF) followed by white space becomes that white space.
  package static func unfold(_ bytes: [UInt8]) -> [UInt8] {
    guard bytes.contains(UInt8(ascii: "\n")) else { return bytes }
    var result: [UInt8] = []
    result.reserveCapacity(bytes.count)
    for byte in bytes where byte != UInt8(ascii: "\r") && byte != UInt8(ascii: "\n") {
      result.append(byte)
    }
    return result
  }

  private struct EncodedWord {
    var charset: String
    var decoded: [UInt8]?
    /// The word is `bytes[start..<end]`.
    var start: Int
    var end: Int
  }

  /// Parses `=?charset?encoding?text?=` starting at `start`, or returns `nil` when there is no
  /// well-formed encoded-word there. `decoded` is `nil` when the encoding or its text is invalid.
  private static func encodedWord(
    in bytes: [UInt8], at start: Int, additional: (any CharsetDecoder)?, builtIn: Bool,
    _ scan: inout TextScan
  ) -> EncodedWord? {
    let question = UInt8(ascii: "?")
    guard start + 1 < bytes.count, bytes[start + 1] == question else { return nil }
    // charset
    var index = start + 2
    let charsetStart = index
    while index < bytes.count, bytes[index] != question {
      guard isTokenByte(bytes[index]) else { return nil }
      index += 1
    }
    guard index < bytes.count, index > charsetStart else { return nil }
    let charset = String(decoding: bytes[charsetStart..<index], as: UTF8.self)
    // encoding
    index += 1
    guard index + 1 < bytes.count, bytes[index + 1] == question else { return nil }
    let encoding = bytes[index] | 0x20  // lower case
    index += 2
    // text, up to "?="
    let textStart = index
    if scan.from <= index, index < scan.stop { index = scan.stop }
    while index + 1 < bytes.count,
      !(bytes[index] == question && bytes[index + 1] == UInt8(ascii: "="))
    {
      let byte = bytes[index]
      guard byte > 0x20, byte < 0x7F else { break }
      index += 1
    }
    scan = TextScan(from: textStart, stop: index)
    guard index + 1 < bytes.count, bytes[index] == question else { return nil }
    let text = Array(bytes[textStart..<index])
    let end = index + 2
    // A word in an unknown charset counts as malformed: it stays raw.
    // With `additional`, any charset may be known; a word it cannot decode stays raw when flushed.
    // Without `builtIn`, a word in a built-in charset counts as unknown: it stays raw.
    let isBuiltIn = Charset(name: charset) != nil
    let known = builtIn ? isBuiltIn || additional != nil : !isBuiltIn && additional != nil
    let decoded: [UInt8]? =
      switch known ? encoding : 0 {
      case UInt8(ascii: "b"): Base64.decode(text)
      case UInt8(ascii: "q"): decodeQ(text)
      default: nil
      }
    return EncodedWord(charset: charset, decoded: decoded, start: start, end: end)
  }

  /// A word's bytes in its charset: the built-in tables first, then `additional`.
  private static func decodeWord(
    _ bytes: [UInt8], charset: String, additional: (any CharsetDecoder)?
  ) -> String? {
    if let builtIn = Charset(name: charset) { return builtIn.decode(bytes) }
    return additional?.decode(bytes, charset: charset)
  }

  private static func isTokenByte(_ byte: UInt8) -> Bool {
    byte > 0x20 && byte < 0x7F && byte != UInt8(ascii: "?") && byte != UInt8(ascii: "=")
  }

  /// The "Q" encoding: `_` is a space, `=XX` a hexadecimal byte, everything else itself.
  private static func decodeQ(_ text: [UInt8]) -> [UInt8]? {
    var result: [UInt8] = []
    result.reserveCapacity(text.count)
    var index = 0
    while index < text.count {
      let byte = text[index]
      switch byte {
      case UInt8(ascii: "_"):
        result.append(0x20)
        index += 1
      case UInt8(ascii: "="):
        guard index + 2 < text.count, let high = hexValue(text[index + 1]),
          let low = hexValue(text[index + 2])
        else { return nil }
        result.append(high << 4 | low)
        index += 3
      default:
        result.append(byte)
        index += 1
      }
    }
    return result
  }

  private static func hexValue(_ byte: UInt8) -> UInt8? {
    switch byte {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
    default: nil
    }
  }
}

/// A small Base64 decoder (standard alphabet), lenient about missing padding.
package enum Base64 {
  package static func decode(_ text: [UInt8]) -> [UInt8]? {
    var result: [UInt8] = []
    result.reserveCapacity(text.count * 3 / 4)
    var accumulator: UInt32 = 0
    var bits = 0
    var sawPadding = false
    for byte in text {
      if byte == UInt8(ascii: "=") {
        sawPadding = true
        continue
      }
      guard !sawPadding, let value = value(of: byte) else { return nil }
      accumulator = accumulator << 6 | UInt32(value)
      bits += 6
      if bits >= 8 {
        bits -= 8
        result.append(UInt8(truncatingIfNeeded: accumulator >> UInt32(bits)))
      }
    }
    // Six leftover bits cannot come from a valid encoding.
    guard bits < 6 else { return nil }
    return result
  }

  package static func encode(_ bytes: [UInt8]) -> String {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    var result: [UInt8] = []
    var index = 0
    while index < bytes.count {
      let chunk = bytes[index..<min(index + 3, bytes.count)]
      var value: UInt32 = 0
      for (offset, byte) in chunk.enumerated() { value |= UInt32(byte) << UInt32(16 - 8 * offset) }
      for position in 0..<4 {
        if position <= chunk.count {
          result.append(alphabet[Int(value >> UInt32(18 - 6 * position) & 0x3F)])
        } else {
          result.append(UInt8(ascii: "="))
        }
      }
      index += 3
    }
    return String(decoding: result, as: UTF8.self)
  }

  private static func value(of byte: UInt8) -> UInt8? {
    switch byte {
    case UInt8(ascii: "A")...UInt8(ascii: "Z"): byte - UInt8(ascii: "A")
    case UInt8(ascii: "a")...UInt8(ascii: "z"): byte - UInt8(ascii: "a") + 26
    case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0") + 52
    case UInt8(ascii: "+"): 62
    case UInt8(ascii: "/"): 63
    default: nil
    }
  }
}
