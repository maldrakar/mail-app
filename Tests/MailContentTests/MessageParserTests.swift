import Foundation
import MailModel
import Testing

@testable import MailContent

/// A fixture as stored: the literal's LF line breaks become CRLF, as on the wire.
func message(_ text: String) -> Data {
  Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)
}

func parse(_ data: Data, limits: MessageParser.Limits = .init()) -> ReadableMessage {
  MessageParser(limits: limits).parse(data)
}

@Suite struct MessageParserTests {
  @Test func plainTextOnly() throws {
    let parsed = parse(
      message(
        """
        From: "Alice Example" <alice@example.com>
        To: bob@example.com, "Carol, C." <carol@example.com>
        Cc: Dave <dave@example.com>
        Subject: Lunch
         tomorrow?
        Date: Fri, 29 May 2026 12:00:00 +0000
        Message-ID: <lunch-1@example.com>
        X-Mailer: Test
        Content-Type: text/plain; charset=utf-8

        Shall we meet at noon?
        -- Alice
        """))
    #expect(parsed.subject == "Lunch tomorrow?")
    #expect(parsed.from == [EmailAddress(name: "Alice Example", address: "alice@example.com")])
    #expect(
      parsed.to == [
        EmailAddress(address: "bob@example.com"),
        EmailAddress(name: "Carol, C.", address: "carol@example.com"),
      ])
    #expect(parsed.cc == [EmailAddress(name: "Dave", address: "dave@example.com")])
    #expect(parsed.date == Date(timeIntervalSince1970: 1_780_056_000))
    #expect(parsed.messageID == "<lunch-1@example.com>")
    #expect(parsed.header("x-mailer") == "Test")
    #expect(parsed.headerFields.count == 8)
    #expect(parsed.plainText == "Shall we meet at noon?\n-- Alice")
    #expect(parsed.html == nil)
    #expect(parsed.body == .plain("Shall we meet at noon?\n-- Alice"))
    #expect(parsed.attachments.isEmpty)
    #expect(parsed.problems.isEmpty)
  }

  @Test func plainTextWithoutAnyMIMEHeaders() {
    let parsed = parse(message("Subject: hi\n\nJust text.\n"))
    #expect(parsed.plainText == "Just text.\n")
  }

  @Test func htmlOnly() {
    let parsed = parse(
      message(
        """
        From: news@example.com
        Subject: News
        MIME-Version: 1.0
        Content-Type: text/html; charset="UTF-8"
        Content-Transfer-Encoding: 8bit

        <html><body><p>Caf\u{E9} news</p></body></html>
        """))
    #expect(parsed.html == "<html><body><p>Café news</p></body></html>")
    #expect(parsed.plainText == nil)
    #expect(parsed.body == .html("<html><body><p>Café news</p></body></html>"))
    #expect(parsed.attachments.isEmpty)
  }

  @Test func alternativeChoosesHTMLAndKeepsText() {
    let parsed = parse(
      message(
        """
        From: a@example.com
        Subject: Both
        Content-Type: multipart/alternative; boundary="alt-1"

        This is a preamble.
        --alt-1
        Content-Type: text/plain; charset=us-ascii

        Plain version.
        --alt-1
        Content-Type: text/html; charset=us-ascii

        <p>HTML version.</p>
        --alt-1--
        Epilogue.
        """))
    #expect(parsed.html == "<p>HTML version.</p>")
    #expect(parsed.plainText == "Plain version.")
    #expect(parsed.body == .html("<p>HTML version.</p>"))
    #expect(parsed.attachments.isEmpty)
    #expect(parsed.problems.isEmpty)
  }

  @Test func alternativeListsANonTextRenditionAsAnAttachment() {
    let parsed = parse(
      message(
        """
        Content-Type: multipart/alternative; boundary=b

        --b
        Content-Type: text/plain

        Invitation.
        --b
        Content-Type: text/calendar; method=REQUEST

        BEGIN:VCALENDAR
        --b--
        """))
    #expect(parsed.plainText == "Invitation.")
    #expect(parsed.attachments.map(\.mediaType) == ["text/calendar"])
  }

  @Test func mixedWithTwoAttachments() throws {
    let parsed = parse(
      message(
        """
        From: a@example.com
        Subject: Files
        Content-Type: multipart/mixed; boundary="mix"

        --mix
        Content-Type: text/plain; charset=utf-8

        See the files.
        --mix
        Content-Type: application/pdf
        Content-Disposition: attachment;
         filename*0*=utf-8''%D0%9E%D1%82%D1%87%D1%91%D1%82;
         filename*1*=%20%D0%B7%D0%B0%20%D0%BC%D0%B0%D0%B9.pdf
        Content-Transfer-Encoding: base64

        JVBERi0xLjQgZmFrZQ==
        --mix
        Content-Type: image/jpeg; name="=?UTF-8?B?0KTQvtGC0L4uanBn?="
        Content-Disposition: attachment
        Content-Transfer-Encoding: base64

        iVBORw0KGgppbWFnZQ==
        --mix--
        """))
    #expect(parsed.plainText == "See the files.")
    #expect(parsed.attachments.count == 2)
    let pdf = try #require(parsed.attachments.first)
    #expect(pdf.fileName == "Отчёт за май.pdf")
    #expect(pdf.mediaType == "application/pdf")
    #expect(pdf.disposition == "attachment")
    #expect(pdf.transferEncoding == .base64)
    #expect(pdf.encodedSize == 20)
    #expect(pdf.estimatedSize == 15)
    #expect(pdf.decodedData() == Data("%PDF-1.4 fake".utf8))
    let image = try #require(parsed.attachments.last)
    #expect(image.fileName == "Фото.jpg")
    #expect(image.mediaType == "image/jpeg")
    #expect(
      image.decodedData()
        == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array("image".utf8)))
    #expect(parsed.problems.isEmpty)
  }

  @Test func attachmentRangesPointIntoTheParsedData() throws {
    let data = message(
      """
      Content-Type: multipart/mixed; boundary=b

      --b
      Content-Type: text/plain

      Body.
      --b
      Content-Type: application/octet-stream
      Content-Transfer-Encoding: binary
      Content-Disposition: attachment; filename=raw.bin

      RAW-BYTES
      --b--
      """)
    let parsed = parse(data)
    let raw = try #require(parsed.attachments.first)
    #expect(raw.fileName == "raw.bin")
    #expect(data[raw.contentRange] == Data("RAW-BYTES".utf8))
    // A part stored as it is decodes to a slice of the data, not a copy.
    #expect(raw.decodedData() == Data("RAW-BYTES".utf8))
    #expect(raw.decodedData().startIndex == raw.contentRange.lowerBound)
  }

  @Test func relatedWithAnInlineImageFoundByContentID() throws {
    let parsed = parse(
      message(
        """
        Content-Type: multipart/related; boundary="rel"; type="text/html"

        --rel
        Content-Type: text/html; charset=utf-8

        <p>Logo: <img src="cid:logo%40example.com"></p>
        --rel
        Content-Type: image/png
        Content-ID: <logo@example.com>
        Content-Transfer-Encoding: base64

        iVBORw0KGgppbWFnZQ==
        --rel--
        """))
    #expect(parsed.html == #"<p>Logo: <img src="cid:logo%40example.com"></p>"#)
    #expect(parsed.attachments.isEmpty)
    #expect(parsed.inlineParts.count == 1)
    let image = try #require(parsed.part(contentID: "cid:logo%40example.com"))
    #expect(image.mediaType == "image/png")
    #expect(image.contentID == "logo@example.com")
    #expect(image.decodedData().prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    #expect(parsed.part(contentID: "<logo@example.com>")?.contentID == "logo@example.com")
    #expect(parsed.part(contentID: "missing@example.com") == nil)
  }

  /// A multipart/related with `html` as its root and `parts` (each its headers and content)
  /// after it.
  private func related(html: String, _ parts: [String]) -> ReadableMessage {
    let rest = parts.map { "--rel\n\($0)\n" }.joined()
    return parse(
      message(
        "Content-Type: multipart/related; boundary=\"rel\"\n\n--rel\n"
          + "Content-Type: text/html; charset=utf-8\n\n\(html)\n\(rest)--rel--\n"))
  }

  /// Only an image the HTML shows in place is an inline part; anything else with a Content-ID
  /// is an attachment, or no client would show it.
  @Test func onlyImagesTheHTMLRefersToAreInline() throws {
    // A PDF with a Content-ID.
    let pdf = related(
      html: "<p>hello</p>",
      ["Content-Type: application/pdf; name=\"secret.pdf\"\nContent-ID: <x1>\n\n%PDF-1.4"])
    #expect(pdf.inlineParts.isEmpty)
    #expect(pdf.attachments.map(\.fileName) == ["secret.pdf"])
    // Even when the HTML names it: only images are shown in place.
    let named = related(
      html: "<a href=\"cid:x1\">x</a><img src=\"cid:x1\">",
      ["Content-Type: application/pdf; name=\"secret.pdf\"\nContent-ID: <x1>\n\n%PDF-1.4"])
    #expect(named.inlineParts.isEmpty)
    #expect(named.attachments.map(\.fileName) == ["secret.pdf"])
    // An image the HTML never refers to.
    let unreferenced = related(
      html: "<p>hello <img src=\"cid:other\"></p>",
      ["Content-Type: image/png; name=\"photo.png\"\nContent-ID: <photo@x>\n\nPNG"])
    #expect(unreferenced.inlineParts.isEmpty)
    #expect(unreferenced.attachments.map(\.fileName) == ["photo.png"])
    // A non-image marked inline.
    let inline = related(
      html: "<img src=\"cid:doc\">",
      [
        "Content-Type: text/plain; name=\"doc.txt\"\nContent-ID: <doc>\nContent-Disposition: inline\n\nText"
      ])
    #expect(inline.inlineParts.isEmpty)
    #expect(inline.attachments.map(\.fileName) == ["doc.txt"])
    // An image marked as an attachment, though referred to.
    let attached = related(
      html: "<img src=\"cid:pic\">",
      [
        "Content-Type: image/gif; name=\"pic.gif\"\nContent-ID: <pic>\nContent-Disposition: attachment\n\nGIF"
      ])
    #expect(attached.inlineParts.isEmpty)
    #expect(attached.attachments.map(\.fileName) == ["pic.gif"])
  }

  /// A referred image is inline however the address writes its Content-ID (case, percent and
  /// character references, angle brackets), in an attribute or in CSS; and the lookup the web
  /// view uses still finds it.
  @Test func referencedImagesAreInlineAndFound() throws {
    let images = [
      ("<Logo@Example.com>", "image/png"), ("<a b@x>", "image/gif"), ("<bg@x>", "image/jpeg"),
      ("<q&r@x>", "image/png"), ("<angle@x>", "image/png"), ("<kept@x>", "image/png"),
    ]
    let parsed = related(
      html: """
        <img src="CID:logo%40example.com"><img src='cid:a%20b@x'>\
        <div style="background: url(&quot;cid:bg@x&quot;)">x</div>\
        <img src="cid:q&amp;r&#64;x"><img src=cid:%3Cangle@x%3E>\
        <p>acid:kept@x is not an address</p>
        """,
      images.map { "Content-Type: \($1)\nContent-ID: \($0)\n\nIMG" })
    #expect(
      parsed.inlineParts.map(\.contentID) == [
        "Logo@Example.com", "a b@x", "bg@x", "q&r@x", "angle@x",
      ])
    #expect(parsed.attachments.map(\.contentID) == ["kept@x"])
    // As the web view's handler asks: what follows `cid:`, percent-decoded.
    for id in ["logo@example.com", "a b@x", "bg@x", "q&r@x", "<angle@x>"] {
      let part = try #require(parsed.part(contentID: id), "\(id)")
      #expect(parsed.inlineParts.contains { $0.contentID == part.contentID }, "\(id)")
    }
  }

  @Test func alternativeWithRelatedHTMLAndNestedInMixed() throws {
    let parsed = parse(
      message(
        """
        Content-Type: multipart/mixed; boundary=outer

        --outer
        Content-Type: multipart/alternative; boundary=alt

        --alt
        Content-Type: text/plain

        Text body.
        --alt
        Content-Type: multipart/related; boundary=rel

        --rel
        Content-Type: text/html

        <img src="cid:pic">
        --rel
        Content-Type: image/gif
        Content-ID: <pic>

        GIF
        --rel--
        --alt--
        --outer
        Content-Type: text/plain; name=notes.txt
        Content-Disposition: attachment

        Notes.
        --outer--
        """))
    #expect(parsed.html == #"<img src="cid:pic">"#)
    #expect(parsed.plainText == "Text body.")
    #expect(parsed.inlineParts.map(\.contentID) == ["pic"])
    #expect(parsed.attachments.map(\.fileName) == ["notes.txt"])
    #expect(parsed.problems.isEmpty)
  }

  @Test func nestedMessageIsAnAttachmentThatCanBeParsed() throws {
    let parsed = parse(
      message(
        """
        From: forwarder@example.com
        Subject: Fwd: Report
        Content-Type: multipart/mixed; boundary=fwd

        --fwd
        Content-Type: text/plain

        Forwarding the report.
        --fwd
        Content-Type: message/rfc822
        Content-Disposition: attachment; filename="report.eml"

        From: Original <original@example.com>
        Subject: Report
        Content-Type: multipart/alternative; boundary=inner

        --inner
        Content-Type: text/plain

        The numbers.
        --inner
        Content-Type: text/html

        <b>The numbers.</b>
        --inner--
        --fwd--
        """))
    #expect(parsed.plainText == "Forwarding the report.")
    let attached = try #require(parsed.attachments.first)
    #expect(attached.isMessage)
    #expect(attached.fileName == "report.eml")
    let inner = try #require(MessageParser().parse(attached))
    #expect(inner.subject == "Report")
    #expect(inner.from == [EmailAddress(name: "Original", address: "original@example.com")])
    #expect(inner.html == "<b>The numbers.</b>")
    #expect(inner.plainText == "The numbers.")
    let zip = parse(message("Content-Type: application/zip\n\nzip")).attachments[0]
    #expect(MessageParser().parse(zip) == nil)
  }

  @Test func formatFlowedIsUnfolded() {
    let parsed = parse(
      message(
        """
        Content-Type: text/plain; charset=utf-8; format=flowed

        This is a long paragraph that the sender's mailer wrapped at a width of\u{20}
        seventy-two characters, with a space before each soft break.
        A hard break follows.

        > Quoted text that was also\u{20}
        > wrapped.
        >> Deeper\u{20}
        >> quote.
         From a space-stuffed line.
        --\u{20}
        Signature
        """))
    #expect(
      parsed.plainText
        == """
        This is a long paragraph that the sender's mailer wrapped at a width of \
        seventy-two characters, with a space before each soft break.
        A hard break follows.

        > Quoted text that was also wrapped.
        >> Deeper quote.
        From a space-stuffed line.
        --\u{20}
        Signature
        """)
  }

  @Test func formatFlowedWithDelSpDeletesTheSpace() {
    let parsed = parse(
      message(
        """
        Content-Type: text/plain; format=flowed; delsp=yes

        Japa\u{20}
        nese words have no spaces.
        """))
    #expect(parsed.plainText == "Japanese words have no spaces.")
  }

  @Test func quotedPrintableWithSoftLineBreaks() {
    let parsed = parse(
      message(
        """
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: quoted-printable

        Caf=C3=A9 au lait, a line that is too long for one quoted-printable line =
        so it continues here.=20
        Trailing white space is dropped.  \t
        An equals sign: 1 =3D 1, a lone = stays, lower case =c3=a9 too.
        """))
    #expect(
      parsed.plainText
        == """
        Café au lait, a line that is too long for one quoted-printable line \
        so it continues here.\u{20}
        Trailing white space is dropped.
        An equals sign: 1 = 1, a lone = stays, lower case é too.
        """)
  }

  @Test func base64WithLineNoise() {
    let parsed = parse(
      message(
        """
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: base64

        0J/RgNC40LLQtdGCLCDQ
          vNC40YAhINCt0YLQviDQv9GA0L7Q\t
        stC10YDQutCwLg==
        """))
    #expect(parsed.plainText == "Привет, мир! Это проверка.")
  }

  @Test func base64ChunksJoinedWithPaddingDecodeEach() {
    let data = Data("aGVsbG8=IHdvcmxk".utf8)
    let decoded = data.withUnsafeBytes { TransferDecoding.data($0, .base64) }
    #expect(decoded == Data("hello world".utf8))
  }

  @Test func nonUTF8CharsetInBodyAndHeaders() {
    var data = message(
      """
      From: =?KOI8-R?B?79Teo9Qg2sEgzcHK?= <reports@example.ru>
      Subject: =?windows-1251?Q?=D1=F7=B8=F2_=B9_5?=
      Content-Type: text/plain; charset=windows-1251
      Content-Transfer-Encoding: 8bit


      """)
    data.append(contentsOf: [0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2])
    let parsed = parse(data)
    #expect(parsed.subject == "Счёт № 5")
    #expect(parsed.from == [EmailAddress(name: "Отчёт за май", address: "reports@example.ru")])
    #expect(parsed.plainText == "Привет")
    #expect(parsed.problems.isEmpty)
  }

  @Test func rawLatin1HeaderBytesAndUndeclaredCharsetAreReadable() {
    var data = Data("Subject: Caf".utf8)
    data.append(0xE9)
    data.append(contentsOf: Data("\r\nContent-Type: text/plain\r\n\r\nNa".utf8))
    data.append(0xEF)
    data.append(contentsOf: Data("ve".utf8))
    let parsed = parse(data)
    #expect(parsed.subject == "Café")
    #expect(parsed.plainText == "Naïve")
  }

  @Test func additionalCharsetsAreUsedForUnknownNames() {
    struct Reversed: CharsetDecoder {
      func decode(_ bytes: [UInt8], charset: String) -> String? {
        guard charset.lowercased() == "x-reversed" else { return nil }
        return String(decoding: bytes.reversed(), as: UTF8.self)
      }
    }
    let data = message(
      """
      Subject: =?x-reversed?Q?olleh?=
      Content-Type: text/plain; charset=X-Reversed

      dlrow
      """)
    let parsed = MessageParser(additionalCharsets: Reversed()).parse(data)
    #expect(parsed.subject == "hello")
    #expect(parsed.plainText == "world")
    #expect(parsed.problems.isEmpty)
    // Without it, the same message is still readable.
    let plain = parse(data)
    #expect(plain.subject == "=?x-reversed?Q?olleh?=")
    #expect(plain.plainText == "dlrow")
    #expect(plain.problems == [.unknownCharset("X-Reversed")])
  }

  @Test func headerFieldTextAndTheMessageAgreeOnAdditionalCharsets() throws {
    struct Reversed: CharsetDecoder {
      func decode(_ bytes: [UInt8], charset: String) -> String? {
        guard charset.lowercased() == "x-reversed" else { return nil }
        return String(decoding: bytes.reversed(), as: UTF8.self)
      }
    }
    let parsed = MessageParser(additionalCharsets: Reversed()).parse(
      message(
        """
        X-Note: =?x-reversed?Q?olleh?= there
        Content-Type: text/plain

        x
        """))
    let field = try #require(parsed.headerFields(named: "x-note").first)
    #expect(parsed.header("X-Note") == "hello there")
    #expect(parsed.text(of: field) == "hello there")
    #expect(field.text(additionalCharsets: Reversed()) == "hello there")
    // The bare field knows the built-in charsets only, as its documentation says.
    #expect(field.text == "=?x-reversed?Q?olleh?= there")
  }

  @Test func addressListsWithGroupsCommentsAndEncodedNames() {
    let parsed = parse(
      message(
        """
        From: =?utf-8?Q?Z=C3=BCrich_Office?= <office@example.ch>
        To: team: one@example.com, Two <two@example.com>;, three@example.com (Three Person)
        Cc: undisclosed-recipients:;
        Content-Type: text/plain

        x
        """))
    #expect(parsed.from == [EmailAddress(name: "Zürich Office", address: "office@example.ch")])
    #expect(
      parsed.to == [
        EmailAddress(address: "one@example.com"),
        EmailAddress(name: "Two", address: "two@example.com"),
        EmailAddress(name: "Three Person", address: "three@example.com"),
      ])
    #expect(parsed.cc.isEmpty)
  }

  @Test func digestPartsDefaultToMessages() throws {
    let parsed = parse(
      message(
        """
        Content-Type: multipart/digest; boundary=d

        --d

        Subject: First

        One.
        --d--
        """))
    let first = try #require(parsed.attachments.first)
    #expect(first.isMessage)
    #expect(MessageParser().parse(first)?.subject == "First")
  }
}
