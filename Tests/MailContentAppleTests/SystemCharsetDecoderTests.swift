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
    }

    @Test func unknownAndUnacceptableNamesAreNotHandled() {
      let names = [
        "", "bogus", "x-bogus", "x-", "*ja", "utf-8 ", " utf-8", "shift_jis//IGNORE",
        "shift_jis//TRANSLIT", "../../../etc/passwd", "/usr/share/i18n", "char", "CHAR",
        "wchar_t", "euc-jp\u{0}", "日本", String(repeating: "a", count: 65),
        "shift_jis" + String(repeating: "-", count: 60),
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
      for charset in Self.hostileCharsets + ["UTF-16", "UTF-7", "Big5-HKSCS", "ISO-2022-KR"] {
        let text = decoder.decode(everyByte, charset: charset)
        #expect(text != nil, "\(charset)")
        if let text { Self.expectBounded(text, from: everyByte, charset: charset) }
      }
    }

    // MARK: Hostile input

    /// The sets hostile input is decoded in: the multi-byte and stateful sets mail uses.
    static let hostileCharsets = [
      "ISO-2022-JP", "Shift_JIS", "EUC-JP", "GB18030", "Big5", "EUC-KR", "KOI8-U",
    ]

    /// Each input byte gives at most one character (U+FFFD when invalid), of at most four
    /// UTF-8 bytes; no ESC is left.
    static func expectBounded(
      _ text: String, from bytes: [UInt8], charset: String,
      sourceLocation: SourceLocation = #_sourceLocation
    ) {
      #expect(
        text.unicodeScalars.count <= bytes.count, "\(charset)", sourceLocation: sourceLocation)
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

    /// 10 MB of random bytes in each set decode within the suite's time limit: the decoder is
    /// linear, so a quadratic step would not finish. No test measures the clock.
    @Test(arguments: hostileCharsets)
    func tenMegabytesOfGarbageDecode(_ charset: String) throws {
      let bytes = Self.randomBytes(10_000_000, seed: 0xC4A2_5E70 &+ UInt64(charset.utf8.count))
      let text = try #require(decoder.decode(bytes, charset: charset))
      Self.expectBounded(text, from: bytes, charset: charset)
      #expect(text.unicodeScalars.count > bytes.count / 10, "\(charset)")
    }

    /// Repeated patterns that make a converter fail at every character or keep it in a state:
    /// lead bytes alone, a valid byte and an invalid one in turn, cut-off four-byte sequences,
    /// escape sequences and shifts. 256 KB of each, in each set.
    @Test(arguments: hostileCharsets)
    func hostilePatternsDecode(_ charset: String) throws {
      let patterns: [[UInt8]] = [
        [0x81], [0xFF], [0x41, 0x81], [0x81, 0x30, 0x81], [0x95, 0x32, 0x82], [0x1B],
        [0x1B, 0x24], [0x1B, 0x24, 0x42], [0x1B, 0x24, 0x42, 0x30], [0x0E, 0x41, 0x0F],
        [0x2B, 0x80], [0x7E, 0x7B, 0xFF], [0x8E], [0x8F, 0xA1],
      ]
      for pattern in patterns {
        let bytes = Array(
          repeatElement(pattern, count: 262_144 / pattern.count).joined())
        let text = try #require(decoder.decode(bytes, charset: charset), "\(pattern)")
        Self.expectBounded(text, from: bytes, charset: charset)
      }
    }

    // MARK: Through the parser

    /// A message in Shift_JIS with an ISO-2022-JP subject, a Big5 sender name and a GB18030
    /// attachment name reads as text, with no unknown charset.
    @Test func aMessageInTheseSetsReadsThroughTheParser() {
      var data = Data(
        ("From: =?Big5?B?pKSk5Q==?= <sender@example.test>\r\n"
          + "Subject: =?ISO-2022-JP?B?GyRCN29MPiVGJTklSBsoQg==?=\r\n"
          + "MIME-Version: 1.0\r\n"
          + "Content-Type: multipart/mixed; boundary=b\r\n\r\n"
          + "--b\r\n"
          + "Content-Type: text/plain; charset=Shift_JIS\r\n"
          + "Content-Transfer-Encoding: 8bit\r\n\r\n").utf8)
      data.append(contentsOf: [150, 123, 149, 182, 130, 197, 130, 183, 129, 66])
      data.append(
        contentsOf: Array(
          ("\r\n--b\r\n"
            + "Content-Type: application/octet-stream\r\n"
            + "Content-Disposition: attachment; filename*=GB18030''%D6%D0%CE%C4.txt\r\n\r\n"
            + "x\r\n--b--\r\n").utf8))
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
      #expect(StoredHeaderText.decode("Re: " + raw, additionalCharsets: decoder) == "Re: 件名テスト")
      var header = MessageHeader(
        uid: 1, subject: raw, from: [EmailAddress(name: "=?Big5?B?pKSk5Q==?=", address: "a@b.c")],
        receivedDate: Date(timeIntervalSince1970: 0))
      header = StoredHeaderText.decode(header, additionalCharsets: decoder)
      #expect(header.subject == "件名テスト")
      #expect(header.from.first?.name == "中文")
      #expect(header.from.first?.address == "a@b.c")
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
