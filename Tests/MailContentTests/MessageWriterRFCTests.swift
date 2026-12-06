import Foundation
import MailModel
import Testing

@testable import MailContent

/// Exact bytes the writer gives: against the RFCs' own examples where they have them (RFC 2047
/// 8, RFC 2231 4), else against bytes worked out by hand from the rules of RFC 2047, 2231, 3676
/// and 2045 (those RFCs give no such strings). A writer and a reader can agree with each other
/// and both be wrong.
@Suite struct MessageWriterRFCTests {
  typealias T = WriterTest

  /// RFC 2047 8: the B-encoded subject of the example, word by word (in UTF-8, which for
  /// ASCII text is the same bytes as the example's ISO-8859-1 and ISO-8859-2).
  @Test func rfc2047BExample() {
    #expect(
      EncodedWords.word(Array("If you can read this yo".utf8), .base64)
        == Array("=?UTF-8?B?SWYgeW91IGNhbiByZWFkIHRoaXMgeW8=?=".utf8))
    #expect(
      EncodedWords.word(Array("u understand the example.".utf8), .base64)
        == Array("=?UTF-8?B?dSB1bmRlcnN0YW5kIHRoZSBleGFtcGxlLg==?=".utf8))
  }

  /// RFC 2047 8: `=?US-ASCII?Q?Keith_Moore?=`, `=?ISO-8859-1?Q?Keld_J=F8rn_Simonsen?=` and
  /// `=?ISO-8859-1?Q?Andr=E9?= Pirard`, in UTF-8: the space as `_`, other bytes as `=XX`.
  @Test func rfc2047QExamples() throws {
    #expect(
      EncodedWords.word(Array("Keith Moore".utf8), .q) == Array("=?UTF-8?Q?Keith_Moore?=".utf8))
    let message = T.message(
      from: EmailAddress(name: "Keith Moore", address: "moore@cs.utk.edu"),
      to: [EmailAddress(name: "Keld Jørn Simonsen", address: "keld@dkuug.dk")],
      cc: [EmailAddress(name: "André Pirard", address: "PIRARD@vm1.ulg.ac.be")],
      subject: "If you can read this you understand the example.")
    let read = try T.write(message)
    #expect(read.fieldLines("From") == ["From: Keith Moore <moore@cs.utk.edu>"])
    #expect(read.fieldLines("To") == ["To: =?UTF-8?Q?Keld_J=C3=B8rn_Simonsen?= <keld@dkuug.dk>"])
    #expect(read.fieldLines("Cc") == ["Cc: =?UTF-8?Q?Andr=C3=A9_Pirard?= <PIRARD@vm1.ulg.ac.be>"])
    #expect(
      read.fieldLines("Subject") == ["Subject: If you can read this you understand the example."])
    T.expectRoundTrip(message, read)
  }

  /// RFC 2047 5 (3): in a phrase, only letters, digits and `! * + - /` stand for themselves;
  /// `=`, `?`, `_`, quotes, parentheses, commas and the rest are encoded.
  @Test func qEncodingKeepsToThePhraseSet() {
    #expect(
      EncodedWords.word(Array("a=b?c_d\"e(f),g.h é".utf8), .q)
        == Array("=?UTF-8?Q?a=3Db=3Fc=5Fd=22e=28f=29=2Cg=2Eh_=C3=A9?=".utf8))
    #expect(
      EncodedWords.word(Array("!*+-/09AZaz".utf8), .q) == Array("=?UTF-8?Q?!*+-/09AZaz?=".utf8))
  }

  /// RFC 2231 4: `title*=us-ascii'en-us'This%20is%20%2A%2A%2Afun%2A%2A%2A`, here in UTF-8
  /// without a language.
  @Test func rfc2231Example() throws {
    #expect(
      try MediaParameters.extendedSections("This is ***fun***", parameter: "title")
        == [Array("title*=UTF-8''This%20is%20%2A%2A%2Afun%2A%2A%2A".utf8)])
  }

  /// The rules of RFC 2231 3 and 4 (not an example of the RFC): a long value in sections `name*0*=charset''...`, `name*1*=...`, split
  /// between characters, every section on a line of its own.
  @Test func rulesOfRFC2231Sections() throws {
    let sections = try MediaParameters.extendedSections(
      String(repeating: "é", count: 30), parameter: "filename")
    let text = sections.map { String(decoding: $0, as: UTF8.self) }
    #expect(
      text == [
        "filename*0*=UTF-8''" + String(repeating: "%C3%A9", count: 9) + ";",
        "filename*1*=" + String(repeating: "%C3%A9", count: 10) + ";",
        "filename*2*=" + String(repeating: "%C3%A9", count: 10) + ";",
        "filename*3*=%C3%A9",
      ])
  }

  @Test func attachmentHeaderWithANonASCIIName() throws {
    let header = try PreparedMessage.attachmentHeader(
      OutgoingAttachment(source: .data(Data()), fileName: "€ rates.txt", mediaType: "text/plain"))
    #expect(
      String(decoding: header, as: UTF8.self) == """
        Content-Type: text/plain; name="=?UTF-8?B?4oKsIHJhdGVzLnR4dA==?="\r
        Content-Disposition: attachment; filename*=UTF-8''%E2%82%AC%20rates.txt\r
        Content-Transfer-Encoding: base64\r
        \r

        """)
    let plain = try PreparedMessage.attachmentHeader(
      OutgoingAttachment(
        source: .data(Data()), fileName: "a \"b\".pdf", mediaType: "application/pdf"))
    #expect(
      String(decoding: plain, as: UTF8.self) == """
        Content-Type: application/pdf; name="a \\"b\\".pdf"\r
        Content-Disposition: attachment; filename="a \\"b\\".pdf"\r
        Content-Transfer-Encoding: base64\r
        \r

        """)
  }

  /// The rules of RFC 3676 (not an example of the RFC, which has none of these strings): by
  /// 4.4, lines starting with a space or `From ` (not `From` alone) are space-stuffed, and so
  /// would be `>` in unquoted text, where here it starts a quote; by 4.3 and 4.5, the signature
  /// separator is left alone and quote marks start every line of a quoted paragraph.
  @Test func rulesOfRFC3676SpaceStuffingAndQuotes() {
    let lines = FlowedWriter.lines(
      "From here\n leading space\n> reply\n>> older\n>\n-- \nsig\n\nFrom")
    #expect(
      lines.map { String(decoding: $0, as: UTF8.self) } == [
        " From here", "  leading space", "> reply", ">> older", ">", "-- ", "sig", "", "From",
      ])
  }

  /// The rules of RFC 3676 4.1 and 4.2 (not an example of the RFC): a long paragraph broken after spaces into lines of at most 78
  /// characters, each but the last ending in a space (soft); with DelSp=no the space is text.
  @Test func rulesOfRFC3676SoftBreaks() {
    let paragraph = Array(repeating: "aaaa", count: 20).joined(separator: " ")
    let first = String(repeating: "aaaa ", count: 15)
    let rest = Array(repeating: "aaaa", count: 5).joined(separator: " ")
    #expect(
      FlowedWriter.lines(paragraph).map { String(decoding: $0, as: UTF8.self) } == [first, rest])
    #expect(
      FlowedWriter.lines(">> " + paragraph).map { String(decoding: $0, as: UTF8.self) } == [
        ">> " + first, ">> " + rest,
      ])
    // A word longer than a line stays whole; a soft line never is `-- ` alone.
    let long = String(repeating: "b", count: 100)
    #expect(
      FlowedWriter.lines("x \(long) y").map { String(decoding: $0, as: UTF8.self) } == [
        "x ", "\(long) ", "y",
      ])
    #expect(
      FlowedWriter.lines("-- " + long).map { String(decoding: $0, as: UTF8.self) } == [
        "-- \(long)"
      ])
    // Spaces at the end of a fixed line go (4.2).
    #expect(FlowedWriter.lines("end   \n").map { String(decoding: $0, as: UTF8.self) } == ["end"])
  }

  /// The rules of RFC 2045 6.7 (not an example of the RFC): `=` as `=3D`, bytes outside printable ASCII as `=XX`, white space at a line's
  /// end encoded, soft breaks keeping lines to 76 characters.
  @Test func rulesOfRFC2045QuotedPrintable() {
    func encoded(_ text: String) -> [String] {
      QuotedPrintableWriter.encode(Array(text.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }
    #expect(encoded("café = ok ") == ["caf=C3=A9 =3D ok=20"])
    #expect(encoded("tab\t") == ["tab=09"])
    #expect(encoded(String(repeating: "a", count: 76)) == [String(repeating: "a", count: 76)])
    #expect(
      encoded(String(repeating: "a", count: 100)) == [
        String(repeating: "a", count: 75) + "=", String(repeating: "a", count: 25),
      ])
    // Never inside an `=XX`.
    #expect(
      encoded(String(repeating: "a", count: 74) + "é") == [
        String(repeating: "a", count: 74) + "=", "=C3=A9",
      ])
    #expect(encoded("From me") == ["=46rom me"])
    #expect(encoded("") == [""])
  }

  /// RFC 5322 3.6.4: `<random@domain>`; RFC 2046 5.1.1: a boundary of bchars, at most 70.
  @Test func messageIDAndBoundaryShapes() {
    var random = SeededGenerator(seed: 5)
    let id = String(
      decoding: PreparedMessage.newMessageID(domain: "example.com", random: &random), as: UTF8.self)
    #expect(id.count == 1 + 32 + 1 + 11 + 1)
    let boundary = String(
      decoding: PreparedMessage.newBoundary(notIn: [], random: &random), as: UTF8.self)
    #expect(boundary.count == 34 && boundary.count <= 70)
    #expect(boundary.hasPrefix("=_"))
    let bchars = Set("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ'()+_,-./:=?")
    #expect(boundary.allSatisfy { bchars.contains($0) })
  }

  /// A whole multipart message, byte for byte.
  @Test func multipartMessageIsExactlyAsExpected() throws {
    let message = T.message(
      subject: "Files", messageID: "files@example.com", text: "Here.\n",
      attachments: [
        OutgoingAttachment(
          source: .data(Data("hello".utf8)), fileName: "a.txt", mediaType: "text/plain")
      ])
    var probe = SeededGenerator(seed: 7)
    let boundary = String(
      decoding: PreparedMessage.newBoundary(notIn: [], random: &probe), as: UTF8.self)
    let read = try T.write(message)
    #expect(
      read.string == """
        Date: Thu, 28 May 2026 20:26:40 +0000\r
        From: Alice Example <alice@example.com>\r
        To: bob@example.org\r
        Subject: Files\r
        Message-ID: <files@example.com>\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed;\r
         boundary="\(boundary)"\r
        \r
        --\(boundary)\r
        Content-Type: text/plain; charset=utf-8; format=flowed; delsp=no\r
        Content-Transfer-Encoding: 7bit\r
        \r
        Here.\r
        \r
        --\(boundary)\r
        Content-Type: text/plain; name="a.txt"\r
        Content-Disposition: attachment; filename="a.txt"\r
        Content-Transfer-Encoding: base64\r
        \r
        aGVsbG8=\r
        --\(boundary)--\r

        """)
    T.expectRoundTrip(message, read)
  }
}
