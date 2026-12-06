import Foundation
import Testing

@testable import MailContent

/// Malformed input never fails the whole message (0021): each case yields plain text or an
/// attachment, and notes what was wrong.
@Suite(.timeLimit(.minutes(1)))
struct MalformedMessageTests {
  @Test func missingFinalBoundary() throws {
    let parsed = parse(
      message(
        """
        Content-Type: multipart/mixed; boundary=b

        --b
        Content-Type: text/plain

        Body text.
        --b
        Content-Type: application/pdf
        Content-Disposition: attachment; filename=cut.pdf

        truncated content
        """))
    #expect(parsed.plainText == "Body text.")
    let attachment = try #require(parsed.attachments.first)
    #expect(attachment.fileName == "cut.pdf")
    #expect(attachment.decodedData() == Data("truncated content".utf8))
    #expect(parsed.problems == [.missingFinalBoundary])
  }

  @Test func wrongBoundaryIsReadAsPlainText() {
    let parsed = parse(
      message(
        """
        Content-Type: multipart/alternative; boundary="expected"

        --other
        Content-Type: text/plain

        Hello.
        --other--
        """))
    #expect(parsed.plainText == "--other\nContent-Type: text/plain\n\nHello.\n--other--")
    #expect(parsed.problems == [.boundaryNotFound])
  }

  @Test func missingBoundaryParameterIsReadAsPlainText() {
    let parsed = parse(message("Content-Type: multipart/mixed\n\nJust some text."))
    #expect(parsed.plainText == "Just some text.")
    #expect(parsed.problems == [.missingBoundary])
  }

  @Test func badBase64IsDecodedAsFarAsItGoes() throws {
    let parsed = parse(
      message(
        """
        Content-Type: multipart/mixed; boundary=b

        --b
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: base64

        SGVsbG8g!!!@@@ZnJvbSBi
        YXNlNjQ
        --b
        Content-Type: application/octet-stream
        Content-Transfer-Encoding: base64

        ====%%%%A
        --b--
        """))
    #expect(parsed.plainText == "Hello from base64")
    let attachment = try #require(parsed.attachments.first)
    #expect(attachment.decodedData().isEmpty)
  }

  @Test func unknownCharsetFallsBackToReadableText() {
    let parsed = parse(
      message(
        """
        Content-Type: text/plain; charset=x-made-up

        Привет
        """))
    #expect(parsed.plainText == "Привет")
    #expect(parsed.problems == [.unknownCharset("x-made-up")])
    var latin = Data("Content-Type: text/plain; charset=x-made-up\r\n\r\nNa".utf8)
    latin.append(contentsOf: [0xEF, 0x76, 0x65])
    #expect(parse(latin).plainText == "Naïve")
  }

  /// Text declared US-ASCII with eight-bit bytes in it reads as text without a charset does:
  /// UTF-8 when valid, otherwise Windows-1252, with no unknown charset reported; so does an
  /// RFC 2231 parameter, which is decoded as a body is. An encoded-word declared US-ASCII
  /// with an eight-bit byte stays as written instead: the header decoder keeps every
  /// encoded-word whose bytes are invalid in its charset as written (invalid UTF-8 too), and
  /// sync stores the subject through the same decoder, so the message list, which leaves
  /// words in a built-in charset as stored, and the reading view agree.
  @Test func eightBitBytesInUSASCIIFallBackToReadableText() {
    var utf8 = Data("Content-Type: text/plain; charset=us-ascii\r\n\r\n".utf8)
    utf8.append(contentsOf: Array("Привет".utf8))
    #expect(parse(utf8).plainText == "Привет")
    #expect(parse(utf8).problems.isEmpty)
    var latin = Data("Content-Type: text/plain; charset=US-ASCII\r\n\r\nNa".utf8)
    latin.append(contentsOf: [0xEF, 0x76, 0x65, 0x20, 0x80])
    #expect(parse(latin).plainText == "Naïve €")
    #expect(parse(latin).problems.isEmpty)
    let named = Data(
      """
      Content-Type: application/octet-stream\r
      Content-Disposition: attachment; filename*=us-ascii''Caf%E9.txt\r
      \r
      x
      """.utf8)
    #expect(parse(named).attachments.first?.fileName == "Café.txt")
    let word = Data(
      "Subject: =?us-ascii?q?Caf=E9?= ok\r\nContent-Type: text/plain\r\n\r\nx".utf8)
    #expect(parse(word).subject == "=?us-ascii?q?Caf=E9?= ok")
  }

  @Test func unknownTransferEncodingMakesAnAttachment() throws {
    let parsed = parse(
      message(
        """
        Subject: Odd
        Content-Type: text/plain
        Content-Transfer-Encoding: x-weird

        begin 644 file
        """))
    #expect(parsed.subject == "Odd")
    #expect(parsed.body == nil)
    let attachment = try #require(parsed.attachments.first)
    #expect(attachment.mediaType == "text/plain")
    #expect(attachment.transferEncoding == .unknown("x-weird"))
    #expect(attachment.decodedData() == Data("begin 644 file".utf8))
    #expect(parsed.problems == [.unknownTransferEncoding("x-weird")])
  }

  @Test func bareLFLineEnds() throws {
    let parsed = MessageParser().parse(
      Data(
        """
        From: a@example.com
        Subject: Unix
         line ends
        Content-Type: multipart/alternative; boundary=b

        --b
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: quoted-printable

        Soft =
        break and caf=C3=A9.
        --b
        Content-Type: text/html

        <p>HTML</p>
        --b--
        """.utf8))
    #expect(parsed.subject == "Unix line ends")
    #expect(parsed.plainText == "Soft break and café.")
    #expect(parsed.html == "<p>HTML</p>")
    #expect(parsed.problems.isEmpty)
  }

  @Test func headersWithoutABody() {
    let parsed = parse(message("From: a@example.com\nSubject: Only headers"))
    #expect(parsed.subject == "Only headers")
    #expect(parsed.from.map(\.address) == ["a@example.com"])
    #expect(parsed.plainText == "")
    #expect(parsed.problems.isEmpty)
    let multipart = parse(message("Subject: x\nContent-Type: multipart/mixed; boundary=b\n"))
    #expect(multipart.plainText == "")
    #expect(multipart.problems == [.boundaryNotFound])
  }

  @Test func emptyAndHeaderlessInput() {
    let empty = MessageParser().parse(Data())
    #expect(empty.headerFields.isEmpty)
    #expect(empty.plainText == "")
    let headerless = parse(message("Not a header line\nSecond line"))
    #expect(headerless.headerFields.isEmpty)
    #expect(headerless.plainText == "Not a header line\nSecond line")
    let mbox = parse(message("From someone@example.com Fri May 29 12:00:00 2026\nSubject: s\n\nb"))
    #expect(mbox.subject == "s")
    #expect(mbox.plainText == "b")
  }

  @Test func unreadableContentTypeIsPlainText() {
    let parsed = parse(message("Content-Type: garbage;;; ===\n\nText."))
    #expect(parsed.plainText == "Text.")
  }

  @Test func oversizedHeaderKeepsItsFirstFieldsAndFindsTheBody() {
    let filler = String(
      repeating: "X-Filler: " + String(repeating: "x", count: 990) + "\n", count: 300)
    let parsed = parse(message("Subject: Big\n" + filler + "Content-Type: text/plain\n\nBody."))
    #expect(parsed.subject == "Big")
    #expect(parsed.headerFields.count < 302)
    #expect(parsed.plainText == "Body.")
    #expect(parsed.problems == [.headerLimitReached])
  }

  @Test func multipartWithoutPartsDoesNotFail() {
    let parsed = parse(message("Content-Type: multipart/mixed; boundary=b\n\n--b--\n"))
    #expect(parsed.body == nil)
    #expect(parsed.attachments.isEmpty)
  }

  // MARK: Limits

  /// A multipart nested deeper than the limit: the levels within it are read, the one beyond
  /// it is an attachment; no recursion beyond the limit, however deep the message goes.
  @Test func nestingDeeperThanTheLimitEndsWithoutError() throws {
    let depth = 2_000
    var text =
      "Content-Type: multipart/mixed; boundary=b0\n\n--b0\nContent-Type: text/plain\n\nTop.\n"
    for level in 0..<depth {
      text += "--b\(level)\nContent-Type: multipart/mixed; boundary=b\(level + 1)\n\n"
    }
    text += "--b\(depth)\nContent-Type: text/plain\n\nDeep.\n"
    for level in (0...depth).reversed() { text += "--b\(level)--\n" }
    let parsed = parse(message(text))
    #expect(parsed.plainText == "Top.")
    #expect(parsed.problems == [.depthLimitReached])
    let beyond = try #require(parsed.attachments.first)
    #expect(beyond.mediaType == "multipart/mixed")
    #expect(parsed.attachments.count == 1)

    let shallow = parse(message(text), limits: .init(maximumDepth: 3))
    #expect(shallow.problems == [.depthLimitReached])
    #expect(shallow.attachments.count == 1)
  }

  /// More parts than the limit: the first ones are read, the rest left out.
  @Test func morePartsThanTheLimitEndsWithoutError() {
    let count = 1_500
    var text =
      "Content-Type: multipart/mixed; boundary=b\n\n--b\nContent-Type: text/plain\n\nBody.\n"
    for index in 0..<count {
      text += "--b\nContent-Type: application/octet-stream; name=f\(index)\n\nx\n"
    }
    text += "--b--\n"
    let parsed = parse(message(text))
    #expect(parsed.plainText == "Body.")
    // The message itself, its body and the attachments make up the limit.
    #expect(parsed.attachments.count == MessageParser.defaultMaximumParts - 2)
    #expect(parsed.problems == [.partLimitReached])

    let small = parse(message(text), limits: .init(maximumParts: 10))
    #expect(small.attachments.count == 8)
    #expect(small.problems == [.partLimitReached])
  }

  /// Seeded mutations of well-formed messages: every one is read without trapping.
  @Test func mutatedMessagesAreAlwaysRead() {
    let seeds = [
      "Content-Type: multipart/mixed; boundary=b\n\n--b\nContent-Type: text/plain; format=flowed\n\n"
        + "a \nb\n--b\nContent-Type: image/png; name*0*=utf-8''%D0%90; name*1=x\nContent-ID: <i>\n"
        + "Content-Transfer-Encoding: base64\n\niVBORw0KGgo=\n--b--\n",
      "Content-Type: multipart/alternative; boundary=\"a\"\n\n--a\nContent-Transfer-Encoding: "
        + "quoted-printable\n\n=C3=A9=\n=ZZ\n--a\nContent-Type: multipart/related; boundary=r\n\n"
        + "--r\nContent-Type: text/html\n\n<p>\n--r\nContent-Type: message/rfc822\n\nSubject: x\n\ny\n"
        + "--r--\n--a--\n",
      "From: \"A\" <a@x>, (c) b@y, g: c@z;\nSubject: =?utf-8?q?x?=\nContent-Type: text/plain; "
        + "charset=koi8-r\n\n\u{FF}\u{FE}",
    ]
    var fuzzer = Fuzzer(
      seed: 0x3E55_A6E5, alphabet: "-=;:\"<>()\\\n\r \tbar/*'%?QB0189AZaz", seeds: seeds)
    for _ in 0..<2_000 {
      let bytes = fuzzer.input()
      let parsed = MessageParser().parse(Data(bytes))
      for part in parsed.attachments {
        #expect(part.contentRange.upperBound <= bytes.count)
        _ = part.decodedData()
        _ = MessageParser().parse(part)
      }
    }
  }
}
