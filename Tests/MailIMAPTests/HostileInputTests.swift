import Foundation
import MailModel
import NIOSSL
import Testing

@testable import MailIMAP

/// A complete FETCH response of a full header fetch whose ENVELOPE date is `date` (an IMAP
/// string or NIL) and whose BODYSTRUCTURE is `structure`.
private func hostileResponse(
  uid: Int, date: String, subject: String = "\"Hello\"",
  structure: String = "(\"TEXT\" \"PLAIN\" NIL NIL NIL \"7BIT\" 1 1 NIL NIL NIL NIL)"
) -> String {
  "* \(uid) FETCH (UID \(uid) FLAGS (\\Seen) INTERNALDATE \"28-May-2026 12:00:00 +0000\" "
    + "RFC822.SIZE 100 ENVELOPE (\(date) \(subject) ((\"Sender\" NIL \"a\" \"x.test\")) NIL NIL "
    + "((NIL NIL \"b\" \"x.test\")) NIL NIL NIL \"<m\(uid)@x.test>\") "
    + "BODYSTRUCTURE \(structure) BODY[HEADER.FIELDS (REFERENCES)] {2}\r\n\r\n)\r\n"
}

/// Serves `responses` to one full header fetch of UIDs 1 to 3 and returns what was delivered.
private func fetchThree(_ responses: String) async throws -> [MessageHeader] {
  let server = try await ScriptedServer.start { session in
    try await prelude(session)
    let tag = try await session.expect("UID FETCH 1:3 ", prefix: true)
    try await session.send(responses + "\(tag) OK done\r\n")
    try await session.drain()
  }
  let connection = try await openInbox(server)
  let headers = try await connection.fetchHeaders(uids: [1...3]) { stream in
    var all: [MessageHeader] = []
    for try await header in stream { all.append(header.header) }
    return all
  }
  await connection.close()
  try await server.result()
  return headers
}

/// Input that any sender (a `Date:` header, an encoded-word) or any server (a mailbox name, a
/// BODYSTRUCTURE) controls must never crash the process: a trap there would stop every sync of
/// every account, on every run.
@Suite(.hangTimeLimit)
struct HostileInputTests {
  static let received = Date(timeIntervalSince1970: 1_779_969_600)

  /// The reproduction of the crash: a `Date:` header with a year of 15 digits overflowed the
  /// calendar arithmetic. The message is delivered without a sent date, with every other field,
  /// and so are its neighbours in the same response.
  @Test func aHugeYearInTheDateHeaderNeitherCrashesNorDropsTheBatch() async throws {
    let headers = try await fetchThree(
      hostileResponse(uid: 1, date: "\"Thu, 28 May 2026 12:00:00 +0000\"")
        + hostileResponse(
          uid: 2, date: "\"Mon, 1 Jan 100000000000000 00:00:00 +0000\"", subject: "\"Hostile\"")
        + hostileResponse(uid: 3, date: "\"Fri, 29 May 2026 08:30:00 +0000\""))
    #expect(headers.map(\.uid) == [1, 2, 3])
    let hostile = try #require(headers.dropFirst().first)
    #expect(hostile.sentDate == nil)
    #expect(hostile.receivedDate == Self.received)
    #expect(hostile.subject == "Hostile")
    #expect(hostile.from == [EmailAddress(name: "Sender", address: "a@x.test")])
    #expect(hostile.to.map(\.address) == ["b@x.test"])
    #expect(hostile.messageIDHeader == "<m2@x.test>")
    #expect(hostile.flags == [.seen])
    #expect(hostile.bodyStructure != nil)
    #expect(headers[0].sentDate == Date(timeIntervalSince1970: 1_779_969_600))
    #expect(headers[2].sentDate == Date(timeIntervalSince1970: 1_780_043_400))
  }
}

extension HostileInputTests {
  /// The earliest and latest instants a parsed date can have: years 1 to 9999, zones of up to
  /// a day.
  static let earliest = Date(timeIntervalSince1970: -62_135_596_800 - 86_400)
  static let latest = Date(timeIntervalSince1970: 253_402_300_800 + 86_400)

  static func isSane(_ date: Date?) -> Bool {
    guard let date else { return true }
    return date >= earliest && date <= latest
  }

  static let nastyDates: [String] = [
    "Mon, 1 Jan 100000000000000 00:00:00 +0000",
    "Mon, 1 Jan 9223372036854775807 00:00:00 +0000",
    "Mon, 1 Jan 9223372036854775808 00:00:00 +0000",
    "Mon, 1 Jan " + String(repeating: "9", count: 99) + " 00:00:00 +0000",
    "Mon, 1 Jan -2026 00:00:00 +0000",
    "Mon, 1 Jan -9223372036854775808 00:00:00 +0000",
    "Mon, 1 Jan +2026 00:00:00 +0000",
    "Mon, 1 Jan 0 00:00:00 +0000",
    "Mon, 1 Jan 0000 00:00:00 +0000",
    "Mon, 1 Jan 10000 00:00:00 +0000",
    "Mon, 0 Jan 2026 00:00:00 +0000",
    "Mon, 32 Jan 2026 00:00:00 +0000",
    "Mon, 99999999999 Jan 2026 00:00:00 +0000",
    "Mon, " + String(repeating: "9", count: 99) + " Jan 2026 00:00:00 +0000",
    "Mon, -1 Jan 2026 00:00:00 +0000",
    "Mon, 1 Jan 2026 25:00:00 +0000",
    "Mon, 1 Jan 2026 24:00:00 +0000",
    "Mon, 1 Jan 2026 23:60:00 +0000",
    "Mon, 1 Jan 2026 23:59:61 +0000",
    "Mon, 1 Jan 2026 99999999999:00:00 +0000",
    "Mon, 1 Jan 2026 -1:00:00 +0000",
    "Mon, 1 Jan 2026 12:00:00:00 +0000",
    "Mon, 1 Jan 2026 12 +0000",
    "Mon, 1 Jan 2026 :: +0000",
    "Mon, 1 Jan 2026 12:00:00 +9999",
    "Mon, 1 Jan 2026 12:00:00 +9959",
    "Mon, 1 Jan 2026 12:00:00 -99999999999999",
    "Mon, 1 Jan 2026 12:00:00 +" + String(repeating: "9", count: 99),
    "Mon, 1 Jan 2026 12:00:00 -2460",
    "Mon, 1 Jan 9999 23:59:59 -2359",
    "Mon, 1 Jan 0001 00:00:00 +2359",
    "Sat, 31 Dec 2016 23:59:60 +0000",
    "",
    " ",
    "\t \r\n \t",
    ",,,,",
    "((((((((((",
    "))))))))))",
    "\u{0}",
    "1\u{0} Jan 2026 00:00:00 +0000",
    "\u{0}\u{0}\u{0}\u{0}\u{0}\u{0}",
    "Пн, 1 Янв 2026 00:00:00 +0000",
    "١ Jan ٢٠٢٦ ٠٠:٠٠:٠٠ +0000",
    "１ Jan ２０２６ 00:00:00 +0000",
    "Mon, 1 Jan 2026 00:00:00 +0000 (" + String(repeating: "x", count: 1_000_000) + ")",
    "Mon, 1 Jan 2026 00:00:00 +0000 " + String(repeating: "(", count: 100_000),
    String(repeating: "\r\n ", count: 100_000) + "1 Jan 2026 00:00:00 +0000",
    String(repeating: "Mon, ", count: 100_000),
    String(repeating: "9", count: 1_000_000),
  ]

  /// Every nasty date returns, with no date or a sane one.
  @Test func nastyDatesNeitherCrashNorProduceInsaneDates() {
    for text in Self.nastyDates {
      let date = MessageDate.parse(text)
      #expect(Self.isSane(date), "\(text.prefix(80))")
    }
  }

  /// What the nasty dates should give, where it is defined.
  @Test func outOfRangeFieldsGiveNoDateAndBoundaryValuesAreRead() {
    let none = [
      "Mon, 1 Jan 100000000000000 00:00:00 +0000", "Mon, 1 Jan 10000 00:00:00 +0000",
      "Mon, 1 Jan -2026 00:00:00 +0000", "Mon, 1 Jan +2026 00:00:00 +0000",
      "Mon, 1 Jan 0000 00:00:00 +0000", "Mon, 0 Jan 2026 00:00:00 +0000",
      "Mon, 32 Jan 2026 00:00:00 +0000", "Mon, 99999999999 Jan 2026 00:00:00 +0000",
      "Mon, 1 Jan 2026 24:00:00 +0000", "Mon, 1 Jan 2026 23:60:00 +0000",
      "Mon, 1 Jan 2026 23:59:61 +0000", "Mon, 1 Jan 2026 12:00:00:00 +0000",
      "Mon, 1 Jan 2026 12 +0000", "", " ", "١ Jan ٢٠٢٦ ٠٠:٠٠:٠٠ +0000",
    ]
    for text in none { #expect(MessageDate.parse(text) == nil, "\(text)") }
    let newYear = Date(timeIntervalSince1970: 1_767_268_800)  // 2026-01-01 12:00:00 UTC
    // Out-of-range zones count as unknown: +0000.
    #expect(MessageDate.parse("Thu, 1 Jan 2026 12:00:00 +9999") == newYear)
    #expect(MessageDate.parse("Thu, 1 Jan 2026 12:00:00 -99999999999999") == newYear)
    #expect(MessageDate.parse("Thu, 1 Jan 2026 12:00:00 +2460") == newYear)
    #expect(MessageDate.parse("Thu, 1 Jan 2026 14:00:00 +0200 (x)") == newYear)
    // A leap second is read as the second before it.
    #expect(
      MessageDate.parse("Sat, 31 Dec 2016 23:59:60 +0000")
        == Date(timeIntervalSince1970: 1_483_228_799))
    // The extremes of the range.
    #expect(
      MessageDate.parse("Fri, 31 Dec 9999 23:59:59 +0000")
        == Date(timeIntervalSince1970: 253_402_300_799))
    #expect(
      MessageDate.parse("Mon, 1 Jan 0001 00:00:00 +0000")
        == Date(timeIntervalSince1970: -62_135_596_800))
    // Obsolete years: two digits, three digits.
    #expect(
      MessageDate.parse("1 Jan 49 12:00:00 +0000") == MessageDate.parse("1 Jan 2049 12:00 GMT"))
    #expect(
      MessageDate.parse("1 Jan 50 12:00:00 +0000") == MessageDate.parse("1 Jan 1950 12:00 GMT"))
    #expect(
      MessageDate.parse("1 Jan 126 12:00:00 +0000") == MessageDate.parse("1 Jan 2026 12:00 GMT"))
    // A long comment and folding are skipped.
    let long = "Thu, 1 Jan 2026 12:00:00 +0000 (" + String(repeating: "x", count: 1_000_000) + ")"
    #expect(MessageDate.parse(long) == newYear)
    #expect(MessageDate.parse("Thu,\r\n 1 Jan\r\n\t2026 12:00:00\r\n +0000") == newYear)
    #expect(MessageDate.parse("Thu, 1 Jan 2026 (a (nested \\) comment) here) 12:00 UT") == newYear)
  }

  @Test func civilDaysRefuseOutOfRangeFields() {
    #expect(MessageDate.daysFromCivil(year: Int.max, month: 1, day: 1) == nil)
    #expect(MessageDate.daysFromCivil(year: Int.min, month: 1, day: 1) == nil)
    #expect(MessageDate.daysFromCivil(year: 0, month: 1, day: 1) == nil)
    #expect(MessageDate.daysFromCivil(year: 2026, month: 13, day: 1) == nil)
    #expect(MessageDate.daysFromCivil(year: 2026, month: 1, day: Int.max) == nil)
    #expect(
      MessageDate.make(
        year: Int.max, month: 1, day: 1, hour: 0, minute: 0, second: 0, zoneMinutes: 0) == nil)
    #expect(
      MessageDate.make(
        year: 2026, month: 1, day: 1, hour: Int.max, minute: Int.min, second: 0,
        zoneMinutes: Int.min) == nil)
  }
}

// MARK: Deterministic fuzzing

/// SplitMix64: a small, seeded generator, so every run feeds the same inputs.
struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64

  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

/// Random and mutated inputs: random bytes from an alphabet that matters to the parser, and
/// valid inputs with bytes replaced, inserted or deleted, chunks repeated and long digit runs
/// spliced in.
struct Fuzzer {
  var generator: SeededGenerator
  let alphabet: [UInt8]
  let seeds: [[UInt8]]

  init(seed: UInt64, alphabet: String, seeds: [String]) {
    generator = SeededGenerator(seed: seed)
    self.alphabet = Array(alphabet.utf8) + [0, 0x7F, 0x80, 0xC3, 0xA9, 0xD0, 0xFF, 0xED, 0xA0]
    self.seeds = seeds.map { Array($0.utf8) }
  }

  mutating func input() -> [UInt8] {
    if Bool.random(using: &generator) || seeds.isEmpty {
      let count = Int.random(in: 0...80, using: &generator)
      return (0..<count).map { _ in alphabet.randomElement(using: &generator)! }
    }
    var bytes = seeds.randomElement(using: &generator)!
    for _ in 0..<Int.random(in: 1...6, using: &generator) {
      let position = Int.random(in: 0...bytes.count, using: &generator)
      switch Int.random(in: 0..<6, using: &generator) {
      case 0 where position < bytes.count:
        bytes[position] = alphabet.randomElement(using: &generator)!
      case 1:
        bytes.insert(alphabet.randomElement(using: &generator)!, at: position)
      case 2 where position < bytes.count:
        bytes.remove(at: position)
      case 3:
        let digits = Int.random(in: 1...40, using: &generator)
        bytes.insert(
          contentsOf: (0..<digits).map { _ in UInt8.random(in: 0x30...0x39, using: &generator) },
          at: position)
      case 4:
        let end = Int.random(in: position...bytes.count, using: &generator)
        bytes.insert(contentsOf: bytes[position..<end], at: position)
      default:
        bytes.insert(contentsOf: [UInt8(ascii: "-"), UInt8(ascii: "+")], at: position)
      }
    }
    return bytes
  }
}

/// Seeded fuzzing of the decoders of sender- and server-controlled text: each must return,
/// without trapping, a valid result. A few thousand cases each, in well under a second.
@Suite(.timeLimit(.minutes(1)))
struct FuzzTests {
  static let cases = 4_000

  @Test func messageDateParsing() {
    var fuzzer = Fuzzer(
      seed: 0x5EED_DA7E, alphabet: "0123456789 :,+-()\\\t\r\nJanFebMayDecMonGMTUTESTPDTZz",
      seeds: [
        "Thu, 28 May 2026 12:00:00 +0000", "29 May 26 15:00 -0300 (comment)",
        "Fri, 31 Dec 9999 23:59:60 GMT", "1 Jan 049 00:00:00 EST",
      ])
    for _ in 0..<Self.cases {
      let bytes = fuzzer.input()
      let date = MessageDate.parse(String(decoding: bytes, as: UTF8.self))
      #expect(HostileInputTests.isSane(date), "\(bytes)")
    }
  }

  @Test func encodedWordDecoding() {
    var fuzzer = Fuzzer(
      seed: 0x0E4C_0DED, alphabet: "=?_ \tQqBbutf-8koi8rwindows1251AZaz09+/=\r\n",
      seeds: [
        "=?utf-8?B?0J/RgNC40LLQtdGC?= world", "=?koi8-r?Q?=EF=D4=DE=A3=D4?= =?koi8-r?Q?_x?=",
        "=?utf-8?q?caf=C3?= =?utf-8?q?=A9?=", "=?windows-1251?B?z/Do4uXy?=", "plain =?x?y?z?=",
        "=?iso-8859-1*en?Q?a_b?=",
      ])
    for _ in 0..<Self.cases {
      let bytes = fuzzer.input()
      let text = HeaderText.decode(bytes)
      // Each input byte gives at most one character of at most three UTF-8 bytes.
      #expect(text.utf8.count <= 3 * bytes.count, "\(bytes)")
    }
  }

  @Test func mailboxNameDecoding() {
    var fuzzer = Fuzzer(
      seed: 0x0007_00F7, alphabet: "&-,+/AZaz09=. ",
      seeds: [
        "&BB8EMAQ,BDoEMA-", "Inbox/&AKM-", "&2D3eAQ-", "&AAo-", "&-&-", "&2D0-", "&3gE-",
        "&2D3YPQ-",
      ])
    for _ in 0..<Self.cases {
      let bytes = fuzzer.input()
      if let name = ModifiedUTF7.decode(bytes) {
        #expect(name.utf8.count <= 3 * bytes.count, "\(bytes)")
        // Whatever decodes encodes to a name that decodes to the same text.
        #expect(ModifiedUTF7.decode(ModifiedUTF7.encode(name)) == name, "\(bytes)")
      }
      _ = ModifiedUTF7.decodeLeniently(bytes)
    }
  }

  /// A hostile certificate's DER (mutated test certificates, truncated, random bytes): read or
  /// refused with an error, never a crash.
  @Test func certificateNameParsing() throws {
    let valid = try [
      TestCertificates.dnsAndIP, TestCertificates.wildcard, TestCertificates.caPEM,
    ].map { try NIOSSLCertificate(bytes: Array($0.utf8), format: .pem).toDERBytes() }
    var generator = SeededGenerator(seed: 0xCE27_1F1C)
    for index in 0..<Self.cases {
      var der = valid[index % valid.count]
      switch index % 4 {
      case 0:
        for _ in 0..<Int.random(in: 1...8, using: &generator) {
          der[Int.random(in: 0..<der.count, using: &generator)] = UInt8.random(
            in: 0...255, using: &generator)
        }
      case 1:
        der = Array(der.prefix(Int.random(in: 0..<der.count, using: &generator)))
      case 2:
        let position = Int.random(in: 0..<der.count, using: &generator)
        der.insert(contentsOf: [0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF], at: position)
      default:
        der = (0..<Int.random(in: 0...300, using: &generator)).map { _ in
          UInt8.random(in: 0...255, using: &generator)
        }
      }
      if let names = try? CertificateNames(der: der) {
        for name in names.dnsNames {
          _ = CertificateNames.matches(pattern: name, name: "mail.example.test")
        }
      }
    }
    // Deeply nested sequences.
    let nested = Array(repeating: [UInt8]([0x30, 0x80]), count: 10_000).flatMap { $0 }
    #expect(throws: (any Error).self) { try CertificateNames(der: nested) }
  }

  @Test func charsetDecoding() {
    let names = [
      "utf-8", "us-ascii", "iso-8859-1", "iso-8859-15", "windows-1251", "windows-1252",
      "windows-1250", "koi8-r", "koi8-u", "iso-8859-5", "iso-8859-2", "ibm866",
    ]
    let charsets = names.compactMap { Charset(name: $0) }
    #expect(charsets.count == names.count)
    // Every byte value through every table.
    let everyByte = (0...255).map { UInt8($0) }
    for charset in charsets {
      if let text = charset.decode(everyByte) {
        #expect(text.unicodeScalars.count == 256)
      }
    }
    var generator = SeededGenerator(seed: 0x0C4A_25E7)
    for _ in 0..<Self.cases {
      let count = Int.random(in: 0...64, using: &generator)
      let bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
      for charset in charsets {
        if let text = charset.decode(bytes) {
          #expect(text.utf8.count <= 3 * bytes.count)
        }
      }
      // Charset names from random bytes, with and without a language suffix.
      let name = String(decoding: bytes.prefix(12), as: UTF8.self)
      _ = Charset(name: name)
      _ = Charset(name: name + "*" + name)
      _ = Base64.decode(bytes)
    }
  }
}

// MARK: Large headers

/// Large headers decode in linear time. The tests check the result only: no test waits for or
/// measures the clock.
@Suite(.timeLimit(.minutes(1)))
struct LargeHeaderTests {
  /// 60,000 adjacent encoded-words (about 840 KB) decode to the joined text. Joining used to
  /// copy the words collected so far for each new one: quadratic.
  @Test func manyAdjacentEncodedWordsAreJoined() {
    let count = 60_000
    let word = "=?utf-8?B?0J/RgA==?="  // "Пр"
    let raw = Array(Array(repeating: word, count: count).joined(separator: " ").utf8)
    #expect(raw.count > 800_000)
    #expect(HeaderText.decode(raw) == String(repeating: "Пр", count: count))
  }

  /// A UTF-8 character split over two adjacent words is still joined, across 60,000 words.
  @Test func splitCharactersAcrossManyWordsAreJoined() {
    let count = 60_000
    let raw = Array(
      Array(repeating: "=?utf-8?Q?=D0?= =?utf-8?Q?=9F?=", count: count).joined(separator: " ")
        .utf8)
    #expect(HeaderText.decode(raw) == String(repeating: "П", count: count))
  }

  /// Text with many `=?` starts and no `?=` used to be scanned from each start to the end:
  /// quadratic. It is kept as it is.
  @Test func manyUnterminatedEncodedWordsAreKeptAsText() {
    let text = String(repeating: "=?a?q?x", count: 150_000)
    #expect(HeaderText.decode(Array(text.utf8)) == text)
    // `?=` at the very end: the text between the last start and it is one (unknown charset)
    // word, kept raw too.
    let terminated = text + "?="
    #expect(HeaderText.decode(Array(terminated.utf8)) == terminated)
    // In a known charset, the first start's word runs to the end; its text is not valid "Q"
    // (`=?u` is no hexadecimal byte), so it is kept raw as well.
    let words = String(repeating: "=?utf-8?q?x", count: 100_000) + "?="
    #expect(HeaderText.decode(Array(words.utf8)) == words)
  }
}

// MARK: Hostile structures

@Suite(.hangTimeLimit)
struct HostileStructureTests {
  /// A message nested 300 levels deep and one with 1,000 parts: the first is beyond the
  /// parser's depth limit and arrives without a structure, the second with every part; the
  /// batch is delivered either way, and the structure's mapping and encoding (recursive) cope.
  ///
  /// (Beyond about 6,700 such parts, swift-nio-imap no longer parses the BODYSTRUCTURE, and its
  /// fallback for unreadable ones gives up beyond 200,000 bytes: see
  /// ``aBodyStructureOfThousandsOfPartsIsUnreadableDataOfThatMessage()``.)
  @Test func deepAndWideBodyStructuresDoNotStopTheBatch() async throws {
    let leaf = "(\"TEXT\" \"PLAIN\" NIL NIL NIL \"7BIT\" 1 1)"
    var deep = leaf
    for _ in 0..<300 { deep = "(\(deep) \"MIXED\")" }
    let wide = "(" + String(repeating: leaf, count: 1_000) + " \"MIXED\")"
    let headers = try await fetchThree(
      hostileResponse(uid: 1, date: "NIL", structure: deep)
        + hostileResponse(uid: 2, date: "NIL", structure: wide)
        + hostileResponse(uid: 3, date: "\"Thu, 28 May 2026 12:00:00 +0000\""))
    #expect(headers.map(\.uid) == [1, 2, 3])
    #expect(headers[0].bodyStructure == nil)
    let structure = try #require(headers[1].bodyStructure.flatMap { MIMEStructure(encoded: $0) })
    #expect(structure.root.parts?.count == 1_000)
    #expect(headers[0].sentDate == nil)
    #expect(headers[2].bodyStructure != nil)
  }

  /// A multipart BODYSTRUCTURE of 7,000 parts (273,010 bytes, within the 1 MiB limit), as any
  /// sender can produce. swift-nio-imap stops parsing such a structure at about 256 KiB (6,710
  /// of these parts are parsed, 6,720 are not), and its fallback gives up beyond 200,000 bytes;
  /// 7,000 parts is just past that, with a margin of about 11 KB. Built once; parsing it is
  /// most of the cost of the test that uses it, so it is no larger than it needs to be.
  static let thousandsOfParts =
    "(" + String(repeating: "(\"TEXT\" \"PLAIN\" NIL NIL NIL \"7BIT\" 1 1)", count: 7_000)
    + " \"MIXED\")"

  /// Serves `responses` to one header fetch of UIDs 1 to 3 (the client may close the connection
  /// while they arrive), and returns what the stream delivered and the error it threw.
  private func fetchThreeFailing(_ responses: String) async throws -> (
    delivered: [UInt32], error: (any Error)?, connectionClosed: Bool
  ) {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:3 ", prefix: true)
      try? await session.send(responses + "\(tag) OK done\r\n")
      try? await session.drain()
    }
    let connection = try await openInbox(server)
    var delivered: [UInt32] = []
    var thrown: (any Error)?
    do {
      try await connection.fetchHeaders(uids: [1...3]) { stream in
        for try await header in stream { delivered.append(header.header.uid) }
      }
    } catch {
      thrown = error
    }
    var closed = false
    do {
      _ = try await connection.examine("INBOX")
    } catch IMAPError.connectionUnavailable {
      closed = true
    }
    await connection.close()
    try await server.result()
    return (delivered, thrown, closed)
  }

  /// The reproduction of a mailbox that stopped syncing for good: the parser fails on one
  /// message's BODYSTRUCTURE of thousands of parts. That is an error about that message's data,
  /// naming it (so the provider can fetch it with minimal items and the rest without it), after
  /// the message before it was delivered; the connection is closed (the byte stream cannot be
  /// trusted after a parser failure).
  @Test func aBodyStructureOfThousandsOfPartsIsUnreadableDataOfThatMessage() async throws {
    let result = try await fetchThreeFailing(
      hostileResponse(uid: 1, date: "NIL")
        + hostileResponse(uid: 2, date: "NIL", structure: Self.thousandsOfParts)
        + hostileResponse(uid: 3, date: "NIL"))
    #expect(result.delivered == [1])
    guard case IMAPError.unreadableMessageData(let uid, let detail)? = result.error else {
      Issue.record("unexpected error: \(String(describing: result.error))")
      return
    }
    #expect(uid == 2)
    #expect(detail.hasPrefix("unparseable response"))
    #expect(result.connectionClosed)
  }

  /// An INTERNALDATE that is no instant (a zone of 24 hours and 60 minutes), which the parser
  /// refuses: an error about that message's data, naming it, not a protocol violation of the
  /// whole fetch.
  @Test func anInvalidInternalDateIsUnreadableDataOfThatMessage() async throws {
    let invalid = hostileResponse(uid: 2, date: "NIL").replacingOccurrences(
      of: "\"28-May-2026 12:00:00 +0000\"", with: "\"28-May-2026 12:00:00 +2460\"")
    let result = try await fetchThreeFailing(hostileResponse(uid: 1, date: "NIL") + invalid)
    #expect(result.delivered == [1])
    guard case IMAPError.unreadableMessageData(let uid, _)? = result.error else {
      Issue.record("unexpected error: \(String(describing: result.error))")
      return
    }
    #expect(uid == 2)
    #expect(result.connectionClosed)
  }
}
