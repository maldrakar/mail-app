/// Decodes text in character sets the built-in tables do not know (for example Japanese, Chinese
/// and Korean sets), supplied by the caller of ``MessageParser``.
///
/// The built-in tables (UTF-8, US-ASCII, ISO-8859-1, -2, -5, -15, Windows-1250, -1251, -1252,
/// KOI8-R, KOI8-U and IBM866) are always tried first; a decoder is asked only for the other
/// names. An implementation over the platform's converters belongs in platform code (0017).
public protocol CharsetDecoder: Sendable {
  /// The text of `bytes` in the charset named `charset` (a MIME name as the message gives it,
  /// in any case), or `nil` when the charset is unknown. For bytes that are invalid in the
  /// charset, an implementation either returns `nil` too or, better, text with U+FFFD in their
  /// place, as the built-in decoding of a UTF-8 body does: `nil` makes a body fall back to
  /// UTF-8 or Windows-1252 (reported as an unknown charset) and leaves an encoded-word as
  /// written.
  func decode(_ bytes: [UInt8], charset: String) -> String?
}

/// Text decoding for message bodies: the declared charset when it is known, a lenient fallback
/// otherwise, so that every body yields text.
struct BodyTextDecoder {
  /// The charsets beyond the built-in tables.
  var additional: (any CharsetDecoder)?

  /// The text of `bytes` in `charset`, and whether the charset was unknown (so a fallback was
  /// used). Invalid UTF-8 in a UTF-8 part becomes U+FFFD where it is invalid; text without a
  /// known charset is UTF-8 when valid, otherwise Windows-1252 (the superset of ISO-8859-1
  /// that mislabelled Western mail is usually in).
  func decode(_ bytes: [UInt8], charset: String?) -> (text: String, unknownCharset: Bool) {
    guard let charset, !charset.isEmpty else { return (fallback(bytes), false) }
    if let builtIn = Charset(name: charset) {
      if let text = builtIn.decode(bytes) { return (text, false) }
      if case .utf8 = builtIn { return (String(decoding: bytes, as: UTF8.self), false) }
      return (fallback(bytes), false)  // US-ASCII with 8-bit bytes
    }
    if let text = additional?.decode(bytes, charset: charset) { return (text, false) }
    return (fallback(bytes), true)
  }

  private func fallback(_ bytes: [UInt8]) -> String {
    if let text = String(validating: bytes, as: UTF8.self) { return text }
    return Charset.windows1252Fallback.decode(bytes) ?? String(decoding: bytes, as: UTF8.self)
  }
}

extension Charset {
  /// Windows-1252, for text whose charset is missing or unknown and that is not UTF-8.
  static let windows1252Fallback = Charset(name: "windows-1252") ?? .latin1
}
