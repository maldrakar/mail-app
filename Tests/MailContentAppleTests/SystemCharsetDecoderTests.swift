// Apple-only, like the decoder: empty without Darwin.
#if canImport(Darwin)
  import Foundation
  import MailContent
  import MailModel
  import Testing

  @testable import MailContentApple

  /// The system's charset decoder: known text in the sets the built-in tables lack, the names
  /// it accepts, invalid bytes, stateful escapes, and hostile input. Samples made with Python's
  /// codecs.
  @Suite(.timeLimit(.minutes(1)))
  struct SystemCharsetDecoderTests {
    let decoder = SystemCharsetDecoder()

    static let samples: [(charset: String, bytes: [UInt8], text: String)] = [
      (
        "ISO-2022-JP",
        [
          27, 36, 66, 70, 124, 75, 92, 56, 108, 36, 78, 37, 70, 37, 45, 37, 57, 37, 72, 27, 40, 66,
        ],
        "日本語のテキスト"
      ),
      (
        "Shift_JIS",
        [147, 250, 150, 123, 140, 234, 130, 204, 131, 101, 131, 76, 131, 88, 131, 103],
        "日本語のテキスト"
      ),
      (
        "EUC-JP", [198, 252, 203, 220, 184, 236, 164, 206, 165, 198, 165, 173, 165, 185, 165, 200],
        "日本語のテキスト"
      ),
      (
        "GB18030",
        [214, 208, 206, 196, 206, 196, 177, 190, 32, 162, 227, 149, 50, 130, 54, 148, 57, 252, 54],
        "中文文本 €𠀀😀"
      ),
      ("GBK", [214, 208, 206, 196, 206, 196, 177, 190], "中文文本"),
      ("GB2312", [214, 208, 206, 196, 206, 196, 177, 190], "中文文本"),
      ("Big5", [164, 164, 164, 229, 164, 229, 165, 187], "中文文本"),
      ("EUC-KR", [199, 209, 177, 185, 190, 238, 32, 197, 216, 189, 186, 198, 174], "한국어 텍스트"),
      ("KOI8-U", [189, 193, 206, 207, 203, 32, 167, 214, 166], "Ґанок їжі"),
    ]

    @Test(arguments: samples.indices)
    func decodesKnownText(_ index: Int) {
      let sample = Self.samples[index]
      #expect(decoder.decode(sample.bytes, charset: sample.charset) == sample.text)
      // Names are matched in any case.
      #expect(decoder.decode(sample.bytes, charset: sample.charset.lowercased()) == sample.text)
      #expect(decoder.decode(sample.bytes, charset: sample.charset.uppercased()) == sample.text)
      // Empty input is empty text.
      #expect(decoder.decode([], charset: sample.charset) == "")
    }

    /// Sets whose CoreFoundation names iconv does not know (the Mac sets) or that CoreFoundation
    /// cannot convert (VISCII, JOHAB). Samples made with Python's codecs, but for Mac Hebrew and
    /// Mac Thai (their letters are where ISO-8859-8 and TIS-620 have them) and VISCII (RFC 1456).
    static let iconvNamedSamples: [(charset: String, bytes: [UInt8], text: String)] = [
      ("x-mac-cyrillic", [143, 240, 232, 226, 180, 242], "Привіт"),
      ("x-mac-ukrainian", [162, 224, 237, 238, 234], "Ґанок"),
      ("x-mac-greek", [182, 236, 236, 192, 228, 225], "Ελλάδα"),
      ("x-mac-ce", [252, 151, 100, 144], "Łódź"),
      ("x-mac-centraleurroman", [252, 151, 100, 144], "Łódź"),
      ("x-mac-turkish", [220, 115, 116, 97, 110, 98, 117, 108], "İstanbul"),
      ("x-mac-icelandic", [222, 151, 114, 221, 117, 114], "Þórður"),
      ("x-mac-croatian", [200, 97, 107, 111, 118, 101, 99], "Čakovec"),
      ("x-mac-romanian", [175, 116, 105, 105, 110, 223, 190], "Știință"),
      ("x-mac-arabic", [211, 228, 199, 229], "سلام"),
      ("x-mac-hebrew", [0xF9, 0xEC, 0xE5, 0xED], "שלום"),
      ("x-mac-thai", [202, 199, 209, 202, 180, 213], "สวัสดี"),
      ("VISCII", [0x02, 0x80, 0xE9], "ẲẠé"),
      ("JOHAB", [208, 101, 138, 130, 180, 225], "한국어"),
      ("windows-1361", [208, 101, 138, 130, 180, 225], "한국어"),
    ]

    @Test(arguments: iconvNamedSamples.indices)
    func decodesSetsIconvNamesItsOwnWay(_ index: Int) {
      let sample = Self.iconvNamedSamples[index]
      #expect(decoder.decode(sample.bytes, charset: sample.charset) == sample.text)
      #expect(decoder.decode(sample.bytes, charset: sample.charset.uppercased()) == sample.text)
      #expect(decoder.decode([], charset: sample.charset) == "")
    }

    /// Invalid bytes in them become U+FFFD, as in every other set.
    @Test func invalidBytesInSetsIconvNamesItsOwnWayAreReplaced() {
      // 0xFF is no character in Mac Thai, 0x80 starts none in JOHAB.
      #expect(decoder.decode([202, 0xFF, 199], charset: "x-mac-thai") == "ส\u{FFFD}ว")
      #expect(decoder.decode([208, 101, 0x80, 0x41], charset: "JOHAB") == "한\u{FFFD}A")
      #expect(decoder.decode([0x41, 0x1B, 0x42], charset: "VISCII") == "A\u{FFFD}B")
    }

    /// Every byte of Mac Hebrew and Mac Arabic reads as CoreFoundation reads it without the
    /// characters it adds (direction overrides, and the private-use mark before Mac Hebrew's
    /// ligature), but for ESC. The only private-use characters left are Mac Hebrew's 0xC2 to
    /// 0xC5, which CoreFoundation reads so too.
    @Test func macHebrewAndMacArabicReadAsCoreFoundationReadsThemWithoutItsAdditions() {
      let added: Set<UInt32> = [0x202C, 0x202D, 0x202E, 0xF86A]
      let sets: [(String, CFStringEncodings)] = [
        ("x-mac-hebrew", .macHebrew), ("x-mac-arabic", .macArabic),
      ]
      for (charset, encoding) in sets {
        for value in 0...255 where value != 0x1B {
          let byte = [UInt8(value)]
          let system = byte.withUnsafeBufferPointer {
            CFStringCreateWithBytes(
              nil, $0.baseAddress, 1, CFStringEncoding(encoding.rawValue), false)
          }
          let expected = (system as String?).map {
            String(String.UnicodeScalarView($0.unicodeScalars.filter { !added.contains($0.value) }))
          }
          let text = decoder.decode(byte, charset: charset)
          #expect(text == expected, "\(charset) \(value)")
          let privateUse = text?.unicodeScalars.contains { (0xE000...0xF8FF).contains($0.value) }
          let known = charset == "x-mac-hebrew" && (0xC2...0xC5).contains(value)
          #expect(privateUse == known, "\(charset) \(value)")
        }
      }
      // The ligature of lamed and holam, and qamats qatan, in a word.
      #expect(
        decoder.decode([0xC0, 0xDE, 0xE0], charset: "x-mac-hebrew") == "\u{05DC}\u{05B9}\u{05C7}א")
      #expect(decoder.decode([0x41, 0x1B], charset: "x-mac-hebrew") == "A\u{FFFD}")
    }

    /// Mac Hebrew's ligature byte is its largest: 20 MB of it give 40 million characters in
    /// 80 MB of UTF-8, four bytes per byte, as the bound allows; checked here at 1 MB.
    @Test func macHebrewLigaturesStayWithinTheBound() throws {
      let bytes = [UInt8](repeating: 0xC0, count: 1_000_000)
      let text = try #require(decoder.decode(bytes, charset: "x-mac-hebrew"))
      #expect(text.unicodeScalars.count == 2 * bytes.count)
      #expect(text.utf8.count == 4 * bytes.count)
      Self.expectBounded(text, from: bytes, charset: "x-mac-hebrew")
    }

    /// KOI8-U is built in, so mail never reaches this decoder with it; where both read it, they
    /// agree on every byte.
    @Test func aBuiltInSetReadsAsTheBuiltInTableReadsIt() throws {
      let everyByte = (0...255).map { UInt8($0) }
      let builtIn = try #require(Charset(name: "KOI8-U")?.decode(everyByte))
      // But for ESC, which this decoder never lets through.
      let expected = String(
        String.UnicodeScalarView(builtIn.unicodeScalars.map { $0 == "\u{1B}" ? "\u{FFFD}" : $0 }))
      #expect(decoder.decode(everyByte, charset: "KOI8-U") == expected)
    }

    @Test func aliasesAndLanguageSuffixesAreAccepted() {
      let shiftJIS: [UInt8] = [147, 250, 150, 123, 140, 234]
      for name in ["SJIS", "csShiftJIS", "MS_Kanji", "x-sjis", "windows-31j", "Shift_JIS*ja"] {
        #expect(decoder.decode(shiftJIS, charset: name) == "日本語", "\(name)")
      }
      let iso2022JP: [UInt8] = [27, 36, 66, 70, 124, 75, 92, 56, 108, 27, 40, 66]
      for name in ["csISO2022JP", "iso-2022-jp*ja-JP"] {
        #expect(decoder.decode(iso2022JP, charset: name) == "日本語", "\(name)")
      }
      let korean: [UInt8] = [199, 209, 177, 185, 190, 238]
      for name in ["ks_c_5601-1987", "korean", "csEUCKR"] {
        #expect(decoder.decode(korean, charset: name) == "한국어", "\(name)")
      }
    }

    /// Labels are read as their supersets, as the WHATWG Encoding Standard reads them: what
    /// the senders' programs write under these names.
    @Test func labelsAreReadAsTheSupersetsSendersWrite() {
      // Windows-31J under Shift_JIS: circled one, ㈱, an IBM extension, small roman one; and
      // 0x5C, 0x7E as ASCII.
      #expect(
        decoder.decode([135, 64, 135, 138, 237, 64, 238, 239, 0x5C, 0x7E], charset: "Shift_JIS")
          == "①㈱纊ⅰ\\~")
      // Windows-949 under EUC-KR: 똠 is outside KS X 1001.
      #expect(decoder.decode([199, 193, 140, 99], charset: "EUC-KR") == "프똠")
      // GBK under GB2312, and GB18030 under GBK: 丂, the euro sign, a four-byte character.
      #expect(decoder.decode([129, 64, 0x80], charset: "GB2312") == "丂€")
      #expect(decoder.decode([129, 64, 149, 50, 130, 54], charset: "GBK") == "丂𠀀")
      // Windows-950 under Big5: box drawing.
      #expect(decoder.decode([164, 164, 0xF9, 0xDD], charset: "Big5") == "中╔")
      // greek, hebrew and arabic as ISO sets, not as the Mac sets CoreFoundation reads them as.
      #expect(decoder.decode([0xE1, 0xE2], charset: "greek") == "αβ")
      #expect(decoder.decode([0xE0, 0xE1], charset: "hebrew") == "אב")
      #expect(decoder.decode([0xC7, 0xC8], charset: "arabic") == "اب")
    }

    /// UTF-16 and UTF-32 follow a byte-order mark, are big-endian without one, and never keep
    /// the mark; whatever the machine's order.
    @Test func unicodeFormsFollowTheirByteOrderMark() {
      #expect(decoder.decode([0, 0x41, 0, 0x42], charset: "UTF-16") == "AB")
      #expect(decoder.decode([0xFE, 0xFF, 0, 0x41], charset: "UTF-16") == "A")
      #expect(decoder.decode([0xFF, 0xFE, 0x41, 0], charset: "UTF-16") == "A")
      #expect(decoder.decode([0xFF, 0xFE, 0x41, 0], charset: "UCS-2") == "A")
      #expect(decoder.decode([0x41, 0], charset: "UTF16LE") == "A")
      #expect(decoder.decode([0xFE, 0xFF, 0, 0x41], charset: "UTF-16BE") == "A")
      #expect(decoder.decode([0, 0, 0, 0x41], charset: "UTF-32") == "A")
      #expect(decoder.decode([0xFF, 0xFE, 0, 0, 0x41, 0, 0, 0], charset: "UTF-32") == "A")
      // Malformed: a lone high surrogate; a code unit cut off at the end, which sends the text
      // through the lossy path, which drops the mark too and skips whole code units.
      #expect(
        decoder.decode([0xFF, 0xFE, 0x00, 0xD8, 0x41, 0x00], charset: "UTF-16") == "\u{FFFD}A")
      #expect(
        decoder.decode([0xFF, 0xFE, 0x41, 0x00, 0x42], charset: "UTF-16LE") == "A\u{FFFD}")
      #expect(
        decoder.decode([0xFF, 0xFE, 0x00, 0xD8, 0x41, 0x00, 0x42], charset: "UTF-16")
          == "\u{FFFD}A\u{FFFD}")
      #expect(
        decoder.decode([0, 0x41, 0xD8, 0x00, 0, 0x42, 0], charset: "UTF-16") == "A\u{FFFD}B\u{FFFD}"
      )
    }

    /// An invalid UTF-32 code unit (a surrogate, a value beyond U+10FFFF, or one cut off at the
    /// end) is one U+FFFD, as an invalid code unit is in UTF-16.
    @Test func anInvalidUTF32CodeUnitIsOneReplacementCharacter() {
      let replaced: [(bytes: [UInt8], charset: String, text: String)] = [
        ([0, 0x11, 0, 0], "UTF-32", "\u{FFFD}"),
        ([0xFF, 0xFF, 0xFF, 0xFF], "UTF-32", "\u{FFFD}"),
        ([0, 0, 0xD8, 0], "UTF-32", "\u{FFFD}"),
        ([0, 0, 0, 0x41, 0x7F, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0x42], "UTF-32BE", "A\u{FFFD}B"),
        ([0x41, 0, 0, 0, 0, 0, 0x11, 0, 0x42, 0, 0, 0], "UTF-32LE", "A\u{FFFD}B"),
        ([0xFF, 0xFE, 0, 0, 0, 0, 0x11, 0, 0x41, 0, 0, 0], "UTF-32", "\u{FFFD}A"),
        ([0, 0, 0, 0x41, 0, 0x11, 0, 0, 0, 0x01, 0xF6], "UTF-32", "A\u{FFFD}\u{FFFD}"),
        ([0, 0, 0, 0x1B, 0, 0x11, 0, 0, 0, 0x01, 0xF6, 0x00], "UTF-32", "\u{FFFD}\u{FFFD}😀"),
      ]
      for (bytes, charset, text) in replaced {
        #expect(decoder.decode(bytes, charset: charset) == text, "\(charset) \(bytes)")
      }
    }

    /// US-ASCII under a name the built-in tables lack refuses eight-bit bytes, as the built-in
    /// US-ASCII does, rather than reading them as Latin-1 with C1 controls.
    @Test func asciiRefusesEightBitBytes() {
      #expect(decoder.decode([0x41, 0x42], charset: "ISO646-IRV:1983") == "AB")
      #expect(decoder.decode([0x41, 0x80, 0xE9], charset: "ISO646-IRV:1983") == nil)
      #expect(decoder.decode([0x41, 0x80], charset: "us") == nil)
    }

    @Test func unknownAndUnacceptableNamesAreNotHandled() {
      let names = [
        "", "bogus", "x-bogus", "x-", "*ja", "utf-8 ", " utf-8", "shift_jis//IGNORE",
        "shift_jis//TRANSLIT", "../../../etc/passwd", "/usr/share/i18n", "char", "CHAR",
        "wchar_t", "euc-jp\u{0}", "日本", String(repeating: "a", count: 65),
        "shift_jis" + String(repeating: "-", count: 60),
        // Names only iconv knows: its own escapes, machine-order and internal forms.
        "JAVA", "C99", "UCS-2-INTERNAL", "UTF-16-INTERNAL", "UCS-4-INTERNAL", "UTF-32-INTERNAL",
        "UCS-2-SWAPPED", "UNICODELITTLE", "UCS-2LE", "UTF-8-MAC",
        // UTF-7, refused as browsers refuse it.
        "UTF-7", "utf-7", "UTF7", "UTF-7-IMAP", "UNICODE-1-1-UTF-7", "CSUNICODE11UTF7",
      ]
      for name in names {
        #expect(
          decoder.decode(Array("text".utf8), charset: name) == nil, "\(name.debugDescription)")
      }
    }

    // MARK: Invalid bytes

    @Test func invalidBytesBecomeReplacementCharactersAndTheRestIsKept() {
      // A byte that starts no character, then 日本, then a lead byte cut off at the end.
      #expect(
        decoder.decode([0xFF, 147, 250, 150, 123, 0x81], charset: "Shift_JIS")
          == "\u{FFFD}日本\u{FFFD}")
      // A lead byte followed by one that cannot end it: the lead goes, the other byte stays.
      #expect(decoder.decode([0xC7, 0x20, 199, 209], charset: "EUC-KR") == "\u{FFFD} 한")
      // A four-byte GB18030 character cut off at the end: each byte that starts none.
      #expect(decoder.decode([214, 208, 149, 50, 130], charset: "GB18030") == "中\u{FFFD}2\u{FFFD}")
      // Characters beyond the Basic Multilingual Plane next to an invalid byte.
      #expect(
        decoder.decode([0xFF, 149, 50, 130, 54, 148, 57, 252, 54, 214, 208], charset: "GB18030")
          == "\u{FFFD}𠀀😀中")
      // Big5 with a stray byte between two characters.
      #expect(decoder.decode([164, 164, 0x80, 164, 229], charset: "Big5") == "中\u{FFFD}文")
      // An eight-bit byte in seven-bit ISO-2022-JP text.
      let iso2022 = decoder.decode(
        [27, 36, 66, 70, 124, 0xC8, 75, 92, 27, 40, 66, 0x41], charset: "ISO-2022-JP")
      #expect(iso2022?.hasPrefix("日") == true, "\(iso2022 ?? "nil")")
      #expect(iso2022?.contains("\u{FFFD}") == true)
      #expect(iso2022?.hasSuffix("A") == true)
    }

    @Test func iso2022EscapesNeverReachTheText() {
      let esc: UInt8 = 0x1B
      let inputs: [[UInt8]] = [
        // A terminal escape sequence in ASCII mode.
        Array("abc".utf8) + [esc] + Array("[31mred".utf8),
        // An unknown escape sequence inside JIS X 0208 text.
        [esc, 36, 66, 70, 124, esc, 0x41, 0x42, 75, 92, esc, 40, 66],
        // A designation with nothing after it, and a lone ESC at the end.
        [esc, 36, 66],
        [0x41, esc],
        // Escapes only.
        Array(repeating: esc, count: 100),
        // Operating system command and device control strings.
        [esc, 0x5D, 0x30, 0x3B, 0x78, 0x07, esc, 0x50, 0x71, esc, 0x5C],
        // An eight-bit byte, which sends the text through the lossy converter, then an escape.
        [0xC8, esc, 0x5B, 0x32, 0x4A],
      ]
      for charset in ["ISO-2022-JP", "ISO-2022-JP-2", "ISO-2022-KR", "ISO-2022-CN"] {
        for input in inputs {
          let text = decoder.decode(input, charset: charset)
          #expect(text != nil, "\(charset)")
          #expect(text?.unicodeScalars.contains("\u{1B}") == false, "\(charset) \(input)")
        }
      }
      #expect(
        decoder.decode(Array("abc".utf8) + [esc] + Array("[31mred".utf8), charset: "ISO-2022-JP")
          == "abc\u{FFFD}[31mred")
      // In an ASCII-based set a stray ESC is replaced too.
      #expect(
        decoder.decode([0x41, esc, 0x5B, 0x32, 0x4A], charset: "Shift_JIS") == "A\u{FFFD}[2J")
    }

    @Test func everyByteValueInEverySetGivesBoundedText() {
      let everyByte = (0...255).map { UInt8($0) }
      let others = [
        "UTF-16", "UTF-16LE", "UTF-32", "Big5-HKSCS", "ISO-2022-JP-2", "ISO-2022-CN",
        "HZ-GB-2312", "EUC-TW", "windows-874", "KOI8-U", "x-mac-cyrillic", "x-mac-thai",
        "x-mac-hebrew", "x-mac-arabic", "VISCII", "JOHAB",
      ]
      for charset in Self.hostileCharsets + others {
        let text = decoder.decode(everyByte, charset: charset)
        #expect(text != nil, "\(charset)")
        if let text { Self.expectBounded(text, from: everyByte, charset: charset) }
      }
    }

    // MARK: Hostile input

    /// The sets hostile input is decoded in: the multi-byte and stateful sets mail uses, and
    /// JOHAB, which iconv alone converts.
    static let hostileCharsets = [
      "ISO-2022-JP", "Shift_JIS", "EUC-JP", "GB18030", "Big5", "EUC-KR", "ISO-2022-KR", "JOHAB",
    ]

    /// Each input byte gives at most one character (U+FFFD when invalid), two in Mac Hebrew
    /// (its ligature byte), and at most four UTF-8 bytes in every set; no ESC is left.
    static func expectBounded(
      _ text: String, from bytes: [UInt8], charset: String,
      sourceLocation: SourceLocation = #_sourceLocation
    ) {
      let characters = charset.lowercased() == "x-mac-hebrew" ? 2 : 1
      #expect(
        text.unicodeScalars.count <= characters * bytes.count, "\(charset)",
        sourceLocation: sourceLocation)
      #expect(text.utf8.count <= 4 * bytes.count, "\(charset)", sourceLocation: sourceLocation)
      let escape = text.utf8.withContiguousStorageIfAvailable { $0.contains(0x1B) }
      #expect(escape == false, "\(charset)", sourceLocation: sourceLocation)
    }

    /// `count` random bytes, the same on every run.
    static func randomBytes(_ count: Int, seed: UInt64) -> [UInt8] {
      var generator = SplitMix64(seed: seed)
      var bytes = [UInt8](repeating: 0, count: count)
      bytes.withUnsafeMutableBytes { buffer in
        var offset = 0
        while offset < buffer.count {
          var value = generator.next()
          let length = min(8, buffer.count - offset)
          withUnsafeBytes(of: &value) { word in
            buffer.baseAddress!.advanced(by: offset).copyMemory(
              from: word.baseAddress!, byteCount: length)
          }
          offset += length
        }
      }
      return bytes
    }

    /// `count` random bytes in `charset` decode to bounded text. Run within a time limit, a
    /// quadratic step would not finish; no test measures the clock.
    static func expectRandomBytesDecode(_ count: Int, charset: String) throws {
      let bytes = randomBytes(count, seed: 0xC4A2_5E70 &+ UInt64(charset.utf8.count))
      let text = try #require(SystemCharsetDecoder().decode(bytes, charset: charset))
      expectBounded(text, from: bytes, charset: charset)
      #expect(text.unicodeScalars.count > bytes.count / 10, "\(charset)")
    }

    /// Repeated patterns that make a converter fail at every character or keep it in a state:
    /// lead bytes alone, a valid byte and an invalid one in turn, cut-off four-byte sequences,
    /// escape sequences and shifts; `size` bytes of each in `charset` decode to bounded text.
    static func expectPatternsDecode(_ size: Int, charset: String) throws {
      let patterns: [[UInt8]] = [
        [0x81], [0xFF], [0x41, 0x81], [0x81, 0x30, 0x81], [0x95, 0x32, 0x82], [0x1B],
        [0x1B, 0x24], [0x1B, 0x24, 0x42], [0x1B, 0x24, 0x42, 0x30], [0x0E, 0x41, 0x0F],
        [0x2B, 0x80], [0x7E, 0x7B, 0xFF], [0x8E], [0x8F, 0xA1],
      ]
      for pattern in patterns {
        let bytes = Array(repeatElement(pattern, count: size / pattern.count).joined())
        let text = try #require(
          SystemCharsetDecoder().decode(bytes, charset: charset), "\(pattern)")
        expectBounded(text, from: bytes, charset: charset)
      }
    }

    /// 1 MB of random bytes in each set (10 MB in ``SystemCharsetDecoderStressTests``).
    @Test(arguments: hostileCharsets)
    func randomBytesDecode(_ charset: String) throws {
      try Self.expectRandomBytesDecode(1_000_000, charset: charset)
    }

    /// 64 KB of each hostile pattern in each set (256 KB in ``SystemCharsetDecoderStressTests``).
    @Test(arguments: hostileCharsets)
    func hostilePatternsDecode(_ charset: String) throws {
      try Self.expectPatternsDecode(65_536, charset: charset)
    }

    // MARK: Through the parser

    /// A message in Shift_JIS with an ISO-2022-JP subject, a Big5 sender name and a GB18030
    /// attachment name reads as text, with no unknown charset.
    @Test func aMessageInTheseSetsReadsThroughTheParser() {
      // Arrays, not `+` chains: newer compilers give up type-checking the long chains.
      let head: [String] = [
        "From: =?Big5?B?pKSk5Q==?= <sender@example.test>\r\n",
        "Subject: =?ISO-2022-JP?B?GyRCN29MPiVGJTklSBsoQg==?=\r\n",
        "MIME-Version: 1.0\r\n",
        "Content-Type: multipart/mixed; boundary=b\r\n\r\n",
        "--b\r\n",
        "Content-Type: text/plain; charset=Shift_JIS\r\n",
        "Content-Transfer-Encoding: 8bit\r\n\r\n",
      ]
      let tail: [String] = [
        "\r\n--b\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Disposition: attachment; filename*=GB18030''%D6%D0%CE%C4.txt\r\n\r\n",
        "x\r\n--b--\r\n",
      ]
      var data = Data(head.joined().utf8)
      data.append(contentsOf: [150, 123, 149, 182, 130, 197, 130, 183, 129, 66])
      data.append(contentsOf: Array(tail.joined().utf8))
      let parsed = MessageParser(additionalCharsets: decoder).parse(data)
      #expect(parsed.subject == "件名テスト")
      #expect(parsed.from.first?.name == "中文")
      #expect(parsed.plainText == "本文です。")
      #expect(parsed.attachments.first?.fileName == "中文.txt")
      #expect(parsed.problems.isEmpty, "\(parsed.problems)")

      // Without the decoder, as on Linux today: the body falls back, the subject stays raw.
      let builtIn = MessageParser().parse(data)
      #expect(builtIn.subject == "=?ISO-2022-JP?B?GyRCN29MPiVGJTklSBsoQg==?=")
      #expect(builtIn.problems == [.unknownCharset("Shift_JIS")])
    }

    /// Headers stored by sync with the encoded-words it could not decode read as text.
    @Test func storedHeadersAreDecoded() {
      let raw = "=?ISO-2022-JP?B?GyRCN29MPiVGJTklSBsoQg==?="
      #expect(
        StoredHeaderText.decode("Re: " + raw, additionalCharsets: decoder, limit: 100)
          == "Re: 件名テスト")
      var header = MessageHeader(
        uid: 1, subject: raw, from: [EmailAddress(name: "=?Big5?B?pKSk5Q==?=", address: "a@b.c")],
        receivedDate: Date(timeIntervalSince1970: 0))
      header = StoredHeaderText.decode(header, additionalCharsets: decoder)
      #expect(header.subject == "件名テスト")
      #expect(header.from.first?.name == "中文")
      #expect(header.from.first?.address == "a@b.c")
    }
  }

  /// The hostile-input tests of ``SystemCharsetDecoderTests`` at ten and four times their size:
  /// 10 MB of random bytes and 256 KB of each pattern in each set. Opt-in, as they take some
  /// 10 seconds in a debug build:
  ///
  ///     MAIL_CHARSET_STRESS=1 swift test --filter SystemCharsetDecoderStressTests
  @Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MAIL_CHARSET_STRESS"] == "1"),
    .timeLimit(.minutes(1)))
  struct SystemCharsetDecoderStressTests {
    @Test(arguments: SystemCharsetDecoderTests.hostileCharsets)
    func tenMegabytesOfRandomBytesDecode(_ charset: String) throws {
      try SystemCharsetDecoderTests.expectRandomBytesDecode(10_000_000, charset: charset)
    }

    @Test(arguments: SystemCharsetDecoderTests.hostileCharsets)
    func largeHostilePatternsDecode(_ charset: String) throws {
      try SystemCharsetDecoderTests.expectPatternsDecode(262_144, charset: charset)
    }
  }

  /// A small seeded generator, so that the hostile input is the same on every run.
  struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var value = state
      value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
      value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
      return value ^ (value >> 31)
    }
  }
#endif
