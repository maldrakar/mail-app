// Apple-only (0017): without Darwin (Linux) this module is empty. A Linux decoder comes with the
// Linux stage (0021); until then Linux reads the built-in charsets only.
#if canImport(Darwin)
  import CoreFoundation
  import Darwin
  import MailContent

  /// Decodes the charsets that `MailContent`'s built-in tables lack (Japanese, Chinese, Korean
  /// and the other sets mail uses) with the system's converters.
  ///
  /// - Names: a name that CoreFoundation's IANA registry knows, in any case (`ISO-2022-JP`,
  ///   `Shift_JIS`, `SJIS`, `x-sjis`, `EUC-JP`, `GB18030`, `GBK`, `GB2312`, `Big5`,
  ///   `Big5-HKSCS`, `EUC-KR`, `ks_c_5601-1987`, `windows-874`, `UTF-16` and many more), and
  ///   that the system's iconv opens too (it decodes invalid text), under that name or under
  ///   iconv's own name for the set: the Mac sets CoreFoundation calls `x-mac-cyrillic`,
  ///   `x-mac-ce` and so on. VISCII and JOHAB, which CoreFoundation names but cannot convert,
  ///   are converted by iconv alone, and so are Mac Hebrew and Mac Arabic (`x-mac-hebrew`,
  ///   `x-mac-arabic`), where CoreFoundation adds direction overrides around spaces and
  ///   punctuation; the two bytes of Mac Hebrew that iconv reads wrongly are corrected
  ///   (``macHebrewTable``). UTF-7 and its aliases are refused, as browsers refuse them: its
  ///   base64 runs can hide any text behind ASCII. Names iconv knows and CoreFoundation does
  ///   not (its own `JAVA`, `C99`, `*-INTERNAL` and the machine-byte-order forms, the
  ///   locale's `char` and `wchar_t`) are never used. An RFC 2231 language suffix
  ///   (`*ja`) is dropped; names with other characters than ASCII letters, digits and `-_.:+`,
  ///   or longer than 64 bytes, are refused, so a sender's name never selects a converter
  ///   option (`//IGNORE`) or a file. A refused or unknown name gives `nil`; no charset is
  ///   ever guessed in its place.
  /// - Labels: as the WHATWG Encoding Standard reads them, as browsers and most mail programs
  ///   do: `Shift_JIS` and its aliases as Windows-31J, `EUC-KR` and its aliases as Windows-949,
  ///   `GB2312` and `GBK` as GB18030, `Big5` as Windows-950, `greek`, `hebrew` and `arabic` as
  ///   ISO-8859-7, -8 and -6. Each is the set that the senders' programs actually write
  ///   (circled numbers in Japanese mail, the Korean syllables outside KS X 1001, GBK
  ///   characters in mail labelled GB2312, the box drawing of Windows Big5) and reads the
  ///   named set's text the same way, except that Shift_JIS 0x5C and 0x7E are `\` and `~`
  ///   (as WHATWG says) rather than `¥` and `‾`.
  /// - UTF-16 and UTF-32 without an order in their name follow a byte-order mark and are
  ///   big-endian without one (RFC 2781), whatever the machine's order. A leading byte-order
  ///   mark (U+FEFF) is never part of the text.
  /// - US-ASCII under a name the built-in tables lack refuses eight-bit bytes (`nil`), as the
  ///   built-in US-ASCII does, rather than reading them as Latin-1.
  /// - Invalid bytes: the text is always decoded, never refused. Text that is valid in its set
  ///   is converted by CoreFoundation, but for the sets iconv alone converts. Otherwise the
  ///   system's iconv converts it (UTF-32 is read here), and each byte it cannot convert (one
  ///   that starts no character, or a character cut off at the end) becomes U+FFFD, decoding
  ///   going on at the next byte (the next code unit in UTF-16 and UTF-32). That is the
  ///   built-in policy for a UTF-8 body, and it keeps a message readable around a bad byte.
  ///   iconv's GB18030 lacks the four-byte characters beyond the Basic Multilingual Plane
  ///   (emoji, rare ideographs); they are decoded here.
  /// - Stateful sets (ISO-2022-JP, -KR, -CN): the converters consume their escape sequences.
  ///   An ESC (U+001B) that is left (a malformed or unknown escape sequence, or a stray ESC in
  ///   any set) becomes U+FFFD, so a terminal escape sequence never reaches the text through
  ///   this decoder. Other control characters are kept, as the built-in tables keep them; a
  ///   client that writes to a terminal strips them, as it does for every charset.
  /// - Cost: time and memory linear in the input, whatever it holds. CoreFoundation converts
  ///   in one pass and stops at the first invalid byte. In the lossy pass every call of iconv
  ///   consumes input or produces output, each invalid byte is skipped by one call, and the
  ///   text grows by a bounded number of bytes per input byte. Each input byte gives at most
  ///   one character (U+FFFD when invalid), except Mac Hebrew's ligature byte, which gives two;
  ///   and at most four UTF-8 bytes in every set.
  public struct SystemCharsetDecoder: CharsetDecoder {
    /// Creates a decoder.
    public init() {}

    public func decode(_ bytes: [UInt8], charset: String) -> String? {
      guard let name = Self.acceptedName(charset) else { return nil }
      let label = Self.labels[name.lowercased()] ?? name
      guard let named = Self.coreFoundationEncoding(named: label) else { return nil }
      let (encoding, mark, unit) = Self.unicodeForm(named, bytes)
      let input = bytes[mark...]
      if encoding == CFStringBuiltInEncodings.ASCII.rawValue {
        guard input.allSatisfy({ $0 < 0x80 }) else { return nil }
        return Self.finished(String(decoding: input, as: UTF8.self))
      }
      if encoding == Self.macHebrew, let table = Self.macHebrewTable {
        return Self.decode(input, table: table)
      }
      var names = [label]
      if let canonical = CFStringConvertEncodingToIANACharSetName(encoding) {
        names.insert(canonical as String, at: 0)
      }
      if let name = Self.iconvNames[encoding] { names.append(name) }
      guard let converter = Self.converter(names) else { return nil }
      defer { _ = iconv_close(converter) }
      // CoreFoundation drops a code unit cut off at the end without a word.
      if input.count % unit == 0, CFStringIsEncodingAvailable(encoding),
        !Self.iconvOnly.contains(encoding), let text = Self.strict(input, encoding: encoding)
      {
        return Self.finished(text)
      }
      if unit == 4 {
        let bigEndian = encoding == CFStringBuiltInEncodings.UTF32BE.rawValue
        return Self.finished(Self.lossyUTF32(input, bigEndian: bigEndian))
      }
      let gb18030 = encoding == CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
      return Self.lossy(input, converter: converter, gb18030: gb18030, unit: unit)
    }

    // MARK: Names

    /// The longest charset name accepted.
    static let maximumNameLength = 64

    /// UTF-7, which CoreFoundation's built-in encodings do not name.
    static let utf7: CFStringEncoding = 0x0400_0100

    /// Labels read as another set (lower case), after the WHATWG Encoding Standard.
    static let labels: [String: String] = {
      var labels: [String: String] = [
        "greek": "ISO-8859-7", "hebrew": "ISO-8859-8", "arabic": "ISO-8859-6",
        // CoreFoundation reads this one as UTF-16 in the machine's order.
        "utf16le": "UTF-16LE",
      ]
      let supersets = [
        "windows-31j": [
          "csshiftjis", "ms932", "ms_kanji", "shift-jis", "shift_jis", "sjis", "windows-31j",
          "x-sjis",
        ],
        "cp949": [
          "cseuckr", "csksc56011987", "euc-kr", "iso-ir-149", "korean", "ks_c_5601-1987",
          "ks_c_5601-1989", "ksc5601", "ksc_5601", "windows-949",
        ],
        "GB18030": [
          "chinese", "csgb2312", "csiso58gb231280", "gb2312", "gb_2312", "gb_2312-80", "gbk",
          "iso-ir-58", "x-gbk",
        ],
        "cp950": ["big5", "csbig5", "x-x-big5"],
      ]
      for (set, aliases) in supersets {
        for alias in aliases { labels[alias] = set }
      }
      return labels
    }()

    /// `charset` without an RFC 2231 language suffix, or `nil` when it is not a plain name.
    static func acceptedName(_ charset: String) -> String? {
      var name = Substring(charset)
      if let star = name.firstIndex(of: "*") { name = name[..<star] }
      guard !name.isEmpty, name.utf8.count <= maximumNameLength,
        name.utf8.allSatisfy(isNameByte)
      else { return nil }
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

    /// iconv's names for sets whose CoreFoundation names it does not know: the Mac sets, and
    /// VISCII and JOHAB, which CoreFoundation cannot convert. Each byte of the other Mac sets
    /// reads alike in both, where both convert it (iconv refuses DEL in most of them). Mac
    /// Hebrew and Mac Arabic do not (``iconvOnly``): CoreFoundation wraps spaces and
    /// punctuation in direction overrides (U+202D or U+202E, then U+202C) and writes a Hebrew
    /// ligature as three characters, so 73 and 72 of their 256 byte values read differently
    /// there, as up to three characters each, where iconv reads one (two bytes of Mac Hebrew
    /// wrongly, see ``macHebrewTable``).
    static let iconvNames: [CFStringEncoding: String] = {
      let names: [(CFStringEncodings, String)] = [
        (.macCyrillic, "MacCyrillic"), (.macUkrainian, "MacUkraine"), (.macGreek, "MacGreek"),
        (.macCentralEurRoman, "MacCentralEurope"), (.macTurkish, "MacTurkish"),
        (.macIcelandic, "MacIceland"), (.macCroatian, "MacCroatian"),
        (.macRomanian, "MacRomania"), (.macArabic, "MacArabic"), (.macHebrew, "MacHebrew"),
        (.macThai, "MacThai"), (.VISCII, "VISCII"), (.windowsKoreanJohab, "JOHAB"),
      ]
      var table: [CFStringEncoding: String] = [:]
      for (encoding, name) in names { table[CFStringEncoding(encoding.rawValue)] = name }
      return table
    }()

    /// Sets that CoreFoundation could convert but iconv alone does: Mac Hebrew and Mac Arabic,
    /// which CoreFoundation reads with characters added (see ``iconvNames``), up to three for
    /// one byte. iconv gives one character per byte; Mac Hebrew is read through
    /// ``macHebrewTable``, built from iconv, which gives two for one byte.
    static let iconvOnly: Set<CFStringEncoding> = [
      macHebrew, CFStringEncoding(CFStringEncodings.macArabic.rawValue),
    ]

    /// Mac Hebrew.
    static let macHebrew = CFStringEncoding(CFStringEncodings.macHebrew.rawValue)

    /// The UTF-8 of each Mac Hebrew byte value: as iconv reads it, but for the two bytes iconv
    /// reads otherwise than CoreFoundation (less its direction overrides). 0xC0, the ligature
    /// of lamed and holam, which iconv reads as the holam alone, is both (U+05DC U+05B9;
    /// CoreFoundation puts the private-use U+F86A before them); 0xDE, qamats qatan, which iconv
    /// reads as the private-use U+F87F, is U+05C7. So one byte gives at most two characters
    /// (0xC0) and at most four UTF-8 bytes (0xC0 too). Bytes 0xC2 to 0xC5 read as the
    /// private-use U+F89B to U+F89E, in iconv and CoreFoundation alike. ESC is U+FFFD, as in
    /// ``lossy(_:converter:gb18030:unit:)``. `nil` when iconv does not know the set.
    static let macHebrewTable: [[UInt8]]? = {
      guard let converter = converter(["MacHebrew"]) else { return nil }
      defer { _ = iconv_close(converter) }
      var table = (0...255).map { byte in
        Array(lossy([UInt8(byte)][...], converter: converter, gb18030: false, unit: 1).utf8)
      }
      table[0xC0] = Array("\u{05DC}\u{05B9}".utf8)
      table[0xDE] = Array("\u{05C7}".utf8)
      return table
    }()

    /// The CoreFoundation encoding named `name`, when it knows one, can convert it (or iconv
    /// can, under ``iconvNames``), and it is not refused.
    static func coreFoundationEncoding(named name: String) -> CFStringEncoding? {
      let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
      guard encoding != kCFStringEncodingInvalidId, encoding != utf7,
        CFStringIsEncodingAvailable(encoding) || iconvNames[encoding] != nil
      else { return nil }
      return encoding
    }

    /// For UTF-16 and UTF-32: the encoding with its byte order (from a byte-order mark, else
    /// big-endian), the length of the mark, and the size of a code unit. Other encodings as
    /// they are, with no mark and one-byte units.
    private static func unicodeForm(_ encoding: CFStringEncoding, _ bytes: [UInt8])
      -> (encoding: CFStringEncoding, mark: Int, unit: Int)
    {
      let prefix = Array(bytes.prefix(4))
      switch encoding {
      case CFStringBuiltInEncodings.UTF16.rawValue:
        if prefix.starts(with: [0xFE, 0xFF]) {
          return (CFStringBuiltInEncodings.UTF16BE.rawValue, 2, 2)
        }
        if prefix.starts(with: [0xFF, 0xFE]) {
          return (CFStringBuiltInEncodings.UTF16LE.rawValue, 2, 2)
        }
        return (CFStringBuiltInEncodings.UTF16BE.rawValue, 0, 2)
      case CFStringBuiltInEncodings.UTF16BE.rawValue, CFStringBuiltInEncodings.UTF16LE.rawValue:
        return (encoding, 0, 2)
      case CFStringBuiltInEncodings.UTF32.rawValue:
        if prefix == [0, 0, 0xFE, 0xFF] {
          return (CFStringBuiltInEncodings.UTF32BE.rawValue, 4, 4)
        }
        if prefix == [0xFF, 0xFE, 0, 0] {
          return (CFStringBuiltInEncodings.UTF32LE.rawValue, 4, 4)
        }
        return (CFStringBuiltInEncodings.UTF32BE.rawValue, 0, 4)
      case CFStringBuiltInEncodings.UTF32BE.rawValue, CFStringBuiltInEncodings.UTF32LE.rawValue:
        return (encoding, 0, 4)
      default:
        return (encoding, 0, 1)
      }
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
    private static func strict(_ bytes: ArraySlice<UInt8>, encoding: CFStringEncoding)
      -> String?
    {
      let string = bytes.withUnsafeBufferPointer { buffer in
        CFStringCreateWithBytes(
          kCFAllocatorDefault, buffer.baseAddress, buffer.count, encoding, false)
      }
      guard let string else { return nil }
      var text = string as String
      text.makeContiguousUTF8()
      return text
    }

    /// The text of single-byte `bytes` through `table`, the UTF-8 of each byte value, written
    /// into one buffer of exactly the text's size.
    private static func decode(_ bytes: ArraySlice<UInt8>, table: [[UInt8]]) -> String {
      var length = 0
      for byte in bytes { length += table[Int(byte)].count }
      return String(unsafeUninitializedCapacity: length) { buffer in
        var count = 0
        for byte in bytes {
          for unit in table[Int(byte)] {
            buffer[count] = unit
            count += 1
          }
        }
        return count
      }
    }

    /// U+FFFD.
    private static let replacement: Unicode.Scalar = "\u{FFFD}"

    /// Room the output keeps for one round of the converter.
    private static let minimumRoom = 64

    /// The text of `bytes` through `converter`, with U+FFFD for each code unit of `unit`
    /// bytes it cannot convert.
    private static func lossy(
      _ bytes: ArraySlice<UInt8>, converter: iconv_t, gb18030: Bool, unit: Int
    ) -> String {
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
          var length = min(unit, left)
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
      // A leading byte-order mark is not text.
      let mark = output.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
      return withoutEscape(output[mark...])
    }

    /// The text of UTF-32 `bytes`, with U+FFFD for each code unit that is no Unicode scalar
    /// value (a surrogate, or beyond U+10FFFF) and for a code unit cut off at the end. Not
    /// through iconv, which writes such a unit out as `?` or as an invalid UTF-8 sequence of
    /// up to six bytes, each of which would read as a U+FFFD of its own.
    private static func lossyUTF32(_ bytes: ArraySlice<UInt8>, bigEndian: Bool) -> String {
      var scalars = String.UnicodeScalarView()
      bytes.withUnsafeBufferPointer { input in
        var offset = 0
        while offset + 4 <= input.count {
          let units = (
            UInt32(input[offset]), UInt32(input[offset + 1]), UInt32(input[offset + 2]),
            UInt32(input[offset + 3])
          )
          let value =
            bigEndian
            ? units.0 << 24 | units.1 << 16 | units.2 << 8 | units.3
            : units.3 << 24 | units.2 << 16 | units.1 << 8 | units.0
          scalars.append(Unicode.Scalar(value) ?? replacement)
          offset += 4
        }
        if offset < input.count { scalars.append(replacement) }
      }
      return String(scalars)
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

    // MARK: Cleaning

    /// `text` without a leading byte-order mark and with every ESC replaced by U+FFFD.
    private static func finished(_ text: String) -> String {
      var text = text
      if text.unicodeScalars.first == "\u{FEFF}" {
        text.unicodeScalars.removeFirst()
      }
      let hasEscape =
        text.utf8.withContiguousStorageIfAvailable { containsEscape($0) }
        ?? text.utf8.contains(0x1B)
      guard hasEscape else { return text }
      var scalars = String.UnicodeScalarView()
      for scalar in text.unicodeScalars {
        scalars.append(scalar == "\u{1B}" ? replacement : scalar)
      }
      return String(scalars)
    }

    /// The text of UTF-8 `bytes` with every ESC replaced by U+FFFD.
    private static func withoutEscape(_ bytes: ArraySlice<UInt8>) -> String {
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
