// Apple-only (0017): without Darwin (Linux) this module is empty. A Linux decoder comes with the
// Linux stage (0021); until then Linux reads the built-in charsets only.
#if canImport(Darwin)
  import CoreFoundation
  import Darwin
  import MailContent

  /// Decodes the charsets that `MailContent`'s built-in tables lack (Japanese, Chinese, Korean
  /// and the other sets mail uses) with the system's converters.
  ///
  /// - Names: any name or alias that CoreFoundation's IANA registry knows, in any case
  ///   (`ISO-2022-JP`, `Shift_JIS`, `SJIS`, `x-sjis`, `EUC-JP`, `GB18030`, `GBK`, `GB2312`,
  ///   `Big5`, `EUC-KR`, `ks_c_5601-1987`, `KOI8-U`, `windows-874`, `UTF-16` and many more),
  ///   and the names only the system's iconv knows. An RFC 2231 language suffix (`*ja`) is
  ///   dropped. Names with other characters than ASCII letters, digits and `-_.:+`, longer than
  ///   64 bytes, and the locale's own sets (`char`, `wchar_t`) are unknown, so a sender's name
  ///   never selects a converter option (`//IGNORE`) or a file. An unknown name gives `nil`;
  ///   no charset is ever guessed in its place.
  /// - Labels: as the WHATWG Encoding Standard reads them, as browsers and most mail programs
  ///   do: `Shift_JIS` and its aliases as Windows-31J, `EUC-KR` and its aliases as Windows-949,
  ///   `GB2312` and `GBK` as GB18030. Each is a superset that the senders' programs actually
  ///   write (circled numbers in Japanese mail, the Korean syllables outside KS X 1001, GBK
  ///   characters in mail labelled GB2312) and reads the named set's text the same way, except
  ///   that Shift_JIS 0x5C and 0x7E are `\` and `~` (as WHATWG says) rather than `¥` and `‾`.
  /// - Invalid bytes: the text is always decoded, never refused. Text that is valid in its set
  ///   is converted by CoreFoundation. Otherwise the system's iconv converts it, and each byte
  ///   it cannot convert (one that starts no character, or a character cut off at the end)
  ///   becomes U+FFFD, decoding going on at the next byte. That is the built-in policy for a
  ///   UTF-8 body, and it keeps a message readable around a bad byte. iconv's GB18030 lacks
  ///   the four-byte characters beyond the Basic Multilingual Plane (emoji, rare ideographs);
  ///   they are decoded here.
  /// - Stateful sets (ISO-2022-JP, -KR, -CN): the converters consume their escape sequences.
  ///   An ESC (U+001B) that is left (a malformed or unknown escape sequence, or a stray ESC in
  ///   any set) becomes U+FFFD, so a terminal escape sequence never reaches the text through
  ///   this decoder. Other control characters are kept, as the built-in tables keep them; a
  ///   client that writes to a terminal strips them, as it does for every charset.
  /// - Cost: time and memory linear in the input, whatever it holds. CoreFoundation converts
  ///   in one pass and stops at the first invalid byte. In the lossy pass every call of iconv
  ///   consumes input or produces output, each invalid byte is skipped by one call, and the
  ///   text grows by a bounded number of bytes per input byte. 10 MB of random bytes takes
  ///   seconds at most.
  public struct SystemCharsetDecoder: CharsetDecoder {
    /// Creates a decoder.
    public init() {}

    public func decode(_ bytes: [UInt8], charset: String) -> String? {
      guard let name = Self.acceptedName(charset) else { return nil }
      let target = Self.supersets[name.lowercased()] ?? name
      let encoding = Self.coreFoundationEncoding(named: target)
      if let encoding, let text = Self.strict(bytes, encoding: encoding) {
        return Self.withoutEscape(text)
      }
      // Invalid in the set, or a set only iconv knows.
      var names = [target]
      if let encoding, let canonical = CFStringConvertEncodingToIANACharSetName(encoding) {
        names.append(canonical as String)
      }
      guard let converter = Self.converter(names) else { return nil }
      defer { _ = iconv_close(converter) }
      let gb18030 = encoding == CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
      return Self.lossy(bytes, converter: converter, gb18030: gb18030)
    }

    // MARK: Names

    /// The longest charset name accepted.
    static let maximumNameLength = 64

    /// The labels read as a superset (lower case), after the WHATWG Encoding Standard.
    static let supersets: [String: String] = {
      var supersets: [String: String] = [:]
      for label in [
        "csshiftjis", "ms932", "ms_kanji", "shift-jis", "shift_jis", "sjis", "windows-31j",
        "x-sjis",
      ] {
        supersets[label] = "windows-31j"
      }
      for label in [
        "cseuckr", "csksc56011987", "euc-kr", "iso-ir-149", "korean", "ks_c_5601-1987",
        "ks_c_5601-1989", "ksc5601", "ksc_5601", "windows-949",
      ] {
        supersets[label] = "cp949"
      }
      for label in [
        "chinese", "csgb2312", "csiso58gb231280", "gb2312", "gb_2312", "gb_2312-80", "gbk",
        "iso-ir-58", "x-gbk",
      ] {
        supersets[label] = "GB18030"
      }
      return supersets
    }()

    /// `charset` without an RFC 2231 language suffix, or `nil` when it is not a plain name.
    static func acceptedName(_ charset: String) -> String? {
      var name = Substring(charset)
      if let star = name.firstIndex(of: "*") { name = name[..<star] }
      guard !name.isEmpty, name.utf8.count <= maximumNameLength,
        name.utf8.allSatisfy(isNameByte)
      else { return nil }
      // The locale's own sets: what they mean depends on the process, not on the message.
      guard !["char", "wchar_t"].contains(name.lowercased()) else { return nil }
      return String(name)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
      switch byte {
      case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
        UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"),
        UInt8(ascii: "."), UInt8(ascii: ":"), UInt8(ascii: "+"):
        true
      default:
        false
      }
    }

    /// The CoreFoundation encoding named `name`, when it knows one and can convert it.
    private static func coreFoundationEncoding(named name: String) -> CFStringEncoding? {
      let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
      guard encoding != kCFStringEncodingInvalidId, CFStringIsEncodingAvailable(encoding) else {
        return nil
      }
      return encoding
    }

    /// An iconv converter to UTF-8 from the first of `names` the system knows.
    private static func converter(_ names: [String]) -> iconv_t? {
      for name in names {
        let converter = iconv_open("UTF-8", name)
        // iconv returns `(iconv_t)-1` for a converter it cannot open.
        if let converter, Int(bitPattern: converter) != -1 { return converter }
      }
      return nil
    }

    // MARK: Converting

    /// The text of `bytes`, or `nil` when they are not valid in `encoding`.
    private static func strict(_ bytes: [UInt8], encoding: CFStringEncoding) -> String? {
      guard
        let string = CFStringCreateWithBytes(
          kCFAllocatorDefault, bytes, bytes.count, encoding, false)
      else { return nil }
      var text = string as String
      text.makeContiguousUTF8()
      return text
    }

    /// U+FFFD.
    private static let replacement: Unicode.Scalar = "\u{FFFD}"

    /// Room the output keeps for one round of the converter.
    private static let minimumRoom = 64

    /// The text of `bytes` through `converter`, with U+FFFD for each byte it cannot convert.
    private static func lossy(_ bytes: [UInt8], converter: iconv_t, gb18030: Bool) -> String {
      var output = [UInt8](repeating: 0, count: bytes.count + bytes.count / 2 + minimumRoom)
      var count = 0
      func makeRoom() {
        if output.count - count < minimumRoom {
          output.append(contentsOf: repeatElement(0, count: output.count))
        }
      }
      // One round of iconv: its result, the error number, and how many bytes it wrote.
      func convert(
        _ next: inout UnsafeMutablePointer<CChar>?, _ left: inout Int, flush: Bool
      ) -> (Int, Int32, Int) {
        makeRoom()
        return output.withUnsafeMutableBufferPointer { buffer in
          let room = buffer.count - count
          var out: UnsafeMutablePointer<CChar>? = UnsafeMutableRawPointer(
            buffer.baseAddress! + count
          ).assumingMemoryBound(to: CChar.self)
          var outLeft = room
          let result =
            flush
            ? iconv(converter, nil, nil, &out, &outLeft)
            : iconv(converter, &next, &left, &out, &outLeft)
          return (result, result == -1 ? errno : 0, room - outLeft)
        }
      }
      func append(_ scalar: Unicode.Scalar) {
        makeRoom()
        UTF8.encode(scalar) { unit in
          output[count] = unit
          count += 1
        }
      }

      bytes.withUnsafeBufferPointer { input in
        guard let start = input.baseAddress else { return }
        // iconv takes `char **` but never writes through the input pointer.
        var next: UnsafeMutablePointer<CChar>? = UnsafeMutableRawPointer(mutating: start)
          .assumingMemoryBound(to: CChar.self)
        var left = input.count
        while left > 0 {
          let (result, failure, written) = convert(&next, &left, flush: false)
          count += written
          // Done, or the output was full: go on with more room.
          guard result == -1, failure != E2BIG || written == 0 else { continue }
          // EILSEQ: a byte that starts no character here; EINVAL: a character cut off at the
          // end. Anything else is treated alike, so that every round moves on.
          var length = 1
          var scalar = replacement
          if gb18030, let found = gb18030Supplementary(input, at: input.count - left) {
            (scalar, length) = (found, 4)
          }
          append(scalar)
          next = next.map { $0 + length }
          left -= length
        }
        // Back to the initial state: a stateful set may have output pending.
        var none: UnsafeMutablePointer<CChar>?
        var nothing = 0
        let (_, _, written) = convert(&none, &nothing, flush: true)
        count += written
      }
      output.removeLast(output.count - count)
      return withoutEscape(output)
    }

    /// The character beyond the Basic Multilingual Plane that the four GB18030 bytes at
    /// `offset` encode, if they do. Those characters follow one another from 0x90308130
    /// (U+10000), each byte counting in its range (GB 18030-2005, 6.3.3).
    static func gb18030Supplementary(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int)
      -> Unicode.Scalar?
    {
      guard offset + 4 <= bytes.count else { return nil }
      let (b1, b2, b3, b4) = (
        Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]),
        Int(bytes[offset + 3])
      )
      guard (0x90...0xE3).contains(b1), (0x30...0x39).contains(b2), (0x81...0xFE).contains(b3),
        (0x30...0x39).contains(b4)
      else { return nil }
      let index = (((b1 - 0x90) * 10 + (b2 - 0x30)) * 126 + (b3 - 0x81)) * 10 + (b4 - 0x30)
      guard index <= 0x10FFFF - 0x10000 else { return nil }
      return Unicode.Scalar(UInt32(0x10000 + index))
    }

    // MARK: Escapes

    /// `text` with every ESC replaced by U+FFFD.
    private static func withoutEscape(_ text: String) -> String {
      var text = text
      let hasEscape =
        text.utf8.withContiguousStorageIfAvailable { containsEscape($0) }
        ?? text.utf8.contains(0x1B)
      guard hasEscape else { return text }
      var scalars = String.UnicodeScalarView()
      for scalar in text.unicodeScalars {
        scalars.append(scalar == "\u{1B}" ? replacement : scalar)
      }
      text = String(scalars)
      return text
    }

    /// The text of UTF-8 `bytes` with every ESC replaced by U+FFFD.
    private static func withoutEscape(_ bytes: [UInt8]) -> String {
      guard bytes.withUnsafeBufferPointer(containsEscape) else {
        return String(decoding: bytes, as: UTF8.self)
      }
      var cleaned: [UInt8] = []
      cleaned.reserveCapacity(bytes.count + 16)
      for byte in bytes {
        if byte == 0x1B {
          cleaned.append(contentsOf: [0xEF, 0xBF, 0xBD])
        } else {
          cleaned.append(byte)
        }
      }
      return String(decoding: cleaned, as: UTF8.self)
    }

    private static func containsEscape(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
      guard let base = bytes.baseAddress, !bytes.isEmpty else { return false }
      return memchr(base, 0x1B, bytes.count) != nil
    }
  }
#endif
