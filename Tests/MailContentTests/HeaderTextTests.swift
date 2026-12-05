import Testing

@testable import MailContent

@Suite struct HeaderTextTests {
  private func decode(_ text: String) -> String {
    HeaderText.decode(Array(text.utf8))
  }

  /// One sample per required charset, in both encodings (vectors made with Python's codecs).
  static let vectors: [(expected: String, b: String, q: String)] = [
    (
      "Привет, мир €", "=?UTF-8?B?0J/RgNC40LLQtdGCLCDQvNC40YAg4oKs?=",
      "=?utf-8?Q?=D0=9F=D1=80=D0=B8=D0=B2=D0=B5=D1=82,_=D0=BC=D0=B8=D1=80_=E2=82=AC?="
    ),
    ("Hello world", "=?US-ASCII?B?SGVsbG8gd29ybGQ=?=", "=?us-ascii?Q?Hello_world?="),
    ("Café déjà vu", "=?ISO-8859-1?B?Q2Fm6SBk6WrgIHZ1?=", "=?iso-8859-1?Q?Caf=E9_d=E9j=E0_vu?="),
    (
      "Prix: 10 € œuvre", "=?ISO-8859-15?B?UHJpeDogMTAgpCC9dXZyZQ==?=",
      "=?iso-8859-15?Q?Prix:_10_=A4_=BDuvre?="
    ),
    ("Счёт № 5", "=?WINDOWS-1251?B?0fe48iC5IDU=?=", "=?windows-1251?Q?=D1=F7=B8=F2_=B9_5?="),
    (
      "“Quoted” – €5", "=?WINDOWS-1252?B?k1F1b3RlZJQgliCANQ==?=",
      "=?windows-1252?Q?=93Quoted=94_=96_=805?="
    ),
    (
      "Отчёт за май", "=?KOI8-R?B?79Teo9Qg2sEgzcHK?=",
      "=?koi8-r?Q?=EF=D4=DE=A3=D4_=DA=C1_=CD=C1=CA?="
    ),
  ]

  @Test(arguments: 0..<vectors.count) func decodesEveryRequiredCharsetInBothEncodings(index: Int) {
    let vector = Self.vectors[index]
    #expect(decode(vector.b) == vector.expected)
    #expect(decode(vector.q) == vector.expected)
  }

  @Test func adjacentWordsJoinWithoutTheWhitespaceBetweenThem() {
    #expect(decode("=?utf-8?q?a?= =?utf-8?q?b?=") == "ab")
    #expect(decode("=?utf-8?q?a?=\r\n =?utf-8?q?b?=") == "ab")
    #expect(decode("=?koi8-r?B?79Teo9Q=?=\t=?utf-8?Q?_ok?=") == "Отчёт ok")
    // A UTF-8 character split across two words is joined as bytes before decoding.
    #expect(decode("=?UTF-8?B?0J/R?= =?UTF-8?B?gNC40LLQtdGC?=") == "Привет")
  }

  @Test func textAroundWordsKeepsItsWhitespace() {
    #expect(decode("Re: =?utf-8?q?caf=C3=A9?= and more") == "Re: café and more")
    #expect(decode("=?utf-8?q?a?= b =?utf-8?q?c?=") == "a b c")
    #expect(decode("plain subject") == "plain subject")
    #expect(decode("") == "")
  }

  @Test func malformedWordsAndUnknownCharsetsStayRaw() {
    #expect(decode("=?x-unknown?q?abc?=") == "=?x-unknown?q?abc?=")
    #expect(decode("=?utf-8?x?abc?=") == "=?utf-8?x?abc?=")
    #expect(decode("=?utf-8?b?!!!?=") == "=?utf-8?b?!!!?=")
    #expect(decode("=?utf-8?q?bad=ZZ?=") == "=?utf-8?q?bad=ZZ?=")
    #expect(decode("=?utf-8?q?unterminated") == "=?utf-8?q?unterminated")
    #expect(decode("=?utf-8?B?/w==?=") == "=?utf-8?B?/w==?=")  // 0xFF is not UTF-8
    // One bad word does not spoil a good neighbour.
    #expect(decode("=?utf-8?q?ok?= =?nope?q?x?=") == "ok =?nope?q?x?=")
    #expect(decode("a=b?c") == "a=b?c")
  }

  @Test func wordsThatCannotBeDecodedKeepTheWhiteSpaceAroundThem() {
    struct Refusing: CharsetDecoder {
      func decode(_ bytes: [UInt8], charset: String) -> String? { nil }
    }
    func decode(_ text: String) -> String {
      HeaderText.decode(Array(text.utf8), additional: Refusing())
    }
    // The additional decoder is asked, refuses, and the words stay as written.
    #expect(decode("=?x-no?q?a?= =?x-no?q?b?= c") == "=?x-no?q?a?= =?x-no?q?b?= c")
    #expect(decode("=?x-no?q?a?=\r\n =?x-no?q?b?=") == "=?x-no?q?a?= =?x-no?q?b?=")
    #expect(decode("=?x-no?q?a?= =?utf-8?q?b?=") == "=?x-no?q?a?= b")
    #expect(decode("=?utf-8?q?a?= =?x-no?q?b?=") == "a =?x-no?q?b?=")
    #expect(decode("=?utf-8?q?a?= =?x-no?q?b?= =?utf-8?q?c?=") == "a =?x-no?q?b?= c")
    // Built-in charsets: joined bytes that are invalid keep the space too.
    #expect(self.decode("=?utf-8?q?ok?= =?utf-8?B?/w==?=") == "=?utf-8?q?ok?= =?utf-8?B?/w==?=")
    // Decoded neighbours still lose it.
    #expect(decode("=?utf-8?q?a?= =?utf-8?q?b?= =?iso-8859-1?q?c?=") == "abc")
  }

  /// Every IANA alias of a built-in set is built in, so that no additional decoder reads it
  /// differently (as Latin-1 for an alias of US-ASCII).
  @Test func everyIANAAliasOfABuiltInSetIsBuiltIn() {
    let aliases = [
      "csUTF8", "iso-ir-6", "ANSI_X3.4-1986", "ISO_646.irv:1991", "us", "IBM367", "cp367",
      "csASCII", "ISO_8859-1:1987", "IBM819", "csISOLatin1", "csISO885915", "cswindows1250",
      "cswindows1251", "cswindows1252", "csKOI8R", "csKOI8U", "ISO_8859-5:1988", "iso-ir-144",
      "csISOLatinCyrillic", "ISO_8859-2:1987", "iso-ir-101", "l2", "csISOLatin2", "csIBM866",
    ]
    for alias in aliases {
      #expect(Charset(name: alias) != nil, "\(alias)")
    }
    // An alias of US-ASCII refuses eight-bit bytes as US-ASCII does, and the body falls back.
    #expect(Charset(name: "us")?.decode([0x41, 0xE9]) == nil)
    #expect(decode("=?us?Q?a=E9?=") == "=?us?Q?a=E9?=")
  }

  @Test func languageSuffixAndAliasesAreAccepted() {
    #expect(decode("=?UTF-8*ru?Q?=D0=B4=D0=B0?=") == "да")
    #expect(decode("=?cp1251?Q?=E4=E0?=") == "да")
    #expect(decode("=?latin1?Q?=E9?=") == "é")
  }

  @Test func rawBytesFallBackToLatin1WhenNotUTF8() {
    #expect(HeaderText.decode([0x43, 0x61, 0x66, 0xE9]) == "Café")
    #expect(HeaderText.decode(Array("Привет".utf8)) == "Привет")
  }

  @Test func foldedHeadersAreUnfolded() {
    #expect(decode("long\r\n subject") == "long subject")
  }

  @Test func base64RoundTrips() {
    for length in 0..<10 {
      let bytes = (0..<length).map { UInt8($0 * 37 & 0xFF) }
      #expect(Base64.decode(Array(Base64.encode(bytes).utf8)) == bytes)
    }
    #expect(Base64.encode(Array("hello".utf8)) == "aGVsbG8=")
  }
}
