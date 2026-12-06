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
    #expect(parsed.inlineCandidates.count == 1)
    #expect(shown(parsed).inline.count == 1)
    #expect(shown(parsed).attachments.isEmpty)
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

  /// The inline parts and attachments of `parsed` once its HTML is sanitised with `limits`, as
  /// the engine sorts them; checks on the way that no part is lost and that the remote-image
  /// choice changes nothing.
  private func shown(
    _ parsed: ReadableMessage, limits: HTMLSanitizer.Limits = HTMLSanitizer.Limits(),
    sourceLocation: SourceLocation = #_sourceLocation
  ) -> (inline: [MessagePart], attachments: [MessagePart]) {
    let sanitizer = HTMLSanitizer(limits: limits)
    let blocked = sanitizer.sanitize(parsed.html ?? "", remoteImages: .blocked)
    let allowed = sanitizer.sanitize(parsed.html ?? "", remoteImages: .allowed)
    #expect(blocked.inlineImages == allowed.inlineImages, sourceLocation: sourceLocation)
    let parts = parsed.parts(showing: blocked.inlineImages)
    #expect(
      parts.inline.count + parts.attachments.count == parsed.attachments.count,
      sourceLocation: sourceLocation)
    return parts
  }

  /// Only an image the sanitised HTML shows in place is an inline part; anything else with a
  /// Content-ID is an attachment, or no client would show it.
  @Test func onlyImagesTheHTMLShowsAreInline() throws {
    // A PDF with a Content-ID.
    let pdf = related(
      html: "<p>hello</p>",
      ["Content-Type: application/pdf; name=\"secret.pdf\"\nContent-ID: <x1>\n\n%PDF-1.4"])
    #expect(pdf.inlineCandidates.isEmpty)
    #expect(shown(pdf).attachments.map(\.fileName) == ["secret.pdf"])
    // Even when the HTML names it: only images are shown in place.
    let named = related(
      html: "<a href=\"cid:x1\">x</a><img src=\"cid:x1\">",
      ["Content-Type: application/pdf; name=\"secret.pdf\"\nContent-ID: <x1>\n\n%PDF-1.4"])
    #expect(shown(named).inline.isEmpty)
    #expect(shown(named).attachments.map(\.fileName) == ["secret.pdf"])
    // A non-image marked inline.
    let inline = related(
      html: "<img src=\"cid:doc\">",
      [
        "Content-Type: text/plain; name=\"doc.txt\"\nContent-ID: <doc>\nContent-Disposition: inline\n\nText"
      ])
    #expect(shown(inline).inline.isEmpty)
    #expect(shown(inline).attachments.map(\.fileName) == ["doc.txt"])
    // An image marked as an attachment, though shown.
    let attached = related(
      html: "<img src=\"cid:pic\">",
      [
        "Content-Type: image/gif; name=\"pic.gif\"\nContent-ID: <pic>\nContent-Disposition: attachment\n\nGIF"
      ])
    #expect(shown(attached).inline.isEmpty)
    #expect(shown(attached).attachments.map(\.fileName) == ["pic.gif"])

    // An image the sanitised HTML does not show, whatever the source seems to say: never
    // referred to, or only where the sanitiser drops it or where nothing loads it (text, a
    // link), or only in a style sheet, whose rules may match nothing (then it is listed, and
    // shown too where a rule applies).
    let image = ["Content-Type: image/png; name=\"photo.png\"\nContent-ID: <pic@x>\n\nPNG"]
    for html in [
      "<p>hello <img src=\"cid:other\"></p>", "<img srcset=\"cid:pic@x 1x\">",
      "<table><tr><td background=\"cid:pic@x\">x</td></tr></table>",
      "<a href=\"cid:pic@x\">x</a>", "<p>see cid:pic@x</p>", "<p>see <b>cid:pic@x</b></p>",
      "<style>p { background: url(cid:pic@x) }</style><p>x</p>",
      "<ul style=\"list-style-image: url(cid:pic@x)\"><li>x</li></ul>",
      "<div style=\"background: url(cid:pic@x) expression(x)\">x</div>",
      "<!-- <img src=\"cid:pic@x\"> -->", "<noscript><img src=\"cid:pic@x\"></noscript>",
      "<img src=\"cid:pic@xx\"><img src=\"acid:pic@x\">",
    ] {
      let parsed = related(html: html, image)
      #expect(parsed.inlineCandidates.count == 1, "\(html)")
      #expect(shown(parsed).inline.isEmpty, "\(html)")
      #expect(shown(parsed).attachments.map(\.fileName) == ["photo.png"], "\(html)")
    }

    // HTML over the sanitiser's limits is shown as text: every image is listed.
    let large = related(html: "<img src=\"cid:pic@x\">" + String(repeating: "x", count: 100), image)
    #expect(shown(large, limits: HTMLSanitizer.Limits(maximumInputBytes: 50)).inline.isEmpty)
    #expect(shown(large).inline.count == 1)

    // Two images whose Content-IDs differ only in case: the one the web view finds is shown,
    // the other is listed.
    let twins = related(
      html: "<img src=\"cid:A@x\">",
      [
        "Content-Type: image/png\nContent-ID: <a@x>\n\nPNG",
        "Content-Type: image/png\nContent-ID: <A@x>\n\nPNG",
      ])
    #expect(shown(twins).inline.map(\.contentID) == ["A@x"])
    #expect(shown(twins).attachments.map(\.contentID) == ["a@x"])
    #expect(twins.part(contentID: "A@x")?.contentID == "A@x")
  }

  /// A shown image is inline however the address writes its Content-ID (case, percent and
  /// character references, also inside the scheme, angle brackets, line breaks, CSS escapes),
  /// in an `img` or an element's background; and the lookup the web view uses finds it.
  @Test func shownImagesAreInlineAndFound() throws {
    let ids = [
      "Logo@Example.com", "a b@x", "bg@x", "q&r@x", "angle@x", "raw@x", "lt@x", "ent@x",
      "colon@x", "newline@x", "esc@x", "kept@x",
    ]
    let parsed = related(
      html: """
        <img src="CID:logo%40example.com"><img src='cid:a%20b@x'>\
        <div style="background: url(&quot;cid:bg@x&quot;)">x</div>\
        <img src="cid:q&amp;r&#64;x"><img src=cid:%3Cangle@x%3E>\
        <img src="cid:<raw@x>"><img src="cid:&lt;lt@x&gt;"><img src="c&#105;d:ent@x">\
        <img src="cid&colon;colon@x"><img src="cid:new
        line@x"><p style="background-image:url(ci\\64:esc@x)">x</p>\
        <p>acid:kept@x is not an address</p>
        """,
      ids.map { "Content-Type: image/png\nContent-ID: <\($0)>\n\nIMG" })
    #expect(shown(parsed).inline.map(\.contentID) == ids.dropLast())
    #expect(shown(parsed).attachments.map(\.contentID) == ["kept@x"])
    // Found by the Content-ID itself, and by a `cid:` address as the web view's handler passes
    // it (as written: the lookup takes the scheme off and percent-decodes once).
    for id in [
      "logo@example.com", "a b@x", "bg@x", "q&r@x", "<angle@x>", "<raw@x>", "<lt@x>", "ent@x",
      "colon@x", "newline@x", "esc@x",
    ] {
      let part = try #require(parsed.part(contentID: id), "\(id)")
      #expect(shown(parsed).inline.contains { $0.contentID == part.contentID }, "\(id)")
      let address = "cid:" + (id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id)
      #expect(parsed.part(contentID: address)?.contentID == part.contentID, "\(address)")
    }
  }

  /// The web view asks for an image by its address as written: the lookup takes the scheme off
  /// once, as the sorting of inline images does, so `cid:cid:x` names the Content-ID `cid:x`.
  /// Without such a part it is a missing image like any other, and the part `x` is listed.
  @Test func anAddressLosesItsSchemeOnce() throws {
    let both = related(
      html: "<img src=\"cid:cid:x\">",
      [
        "Content-Type: image/png\nContent-ID: <x>\n\nX",
        "Content-Type: image/png\nContent-ID: <cid:x>\n\nC",
      ])
    #expect(both.part(contentID: "cid:cid:x")?.contentID == "cid:x")
    #expect(both.part(contentID: "cid:x")?.contentID == "x")
    #expect(shown(both).inline.map(\.contentID) == ["cid:x"])
    #expect(shown(both).attachments.map(\.contentID) == ["x"])

    let missing = related(
      html: "<img src=\"cid:cid:x\">", ["Content-Type: image/png\nContent-ID: <x>\n\nX"])
    #expect(missing.part(contentID: "cid:cid:x") == nil)
    #expect(shown(missing).inline.isEmpty)
    #expect(shown(missing).attachments.map(\.contentID) == ["x"])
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
    #expect(shown(parsed).inline.map(\.contentID) == ["pic"])
    #expect(shown(parsed).attachments.map(\.fileName) == ["notes.txt"])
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

  @Test func quotedLocalPartsKeepTheirWhiteSpace() {
    func addresses(_ field: String) -> [EmailAddress] {
      AddressList.parse(Array(field.utf8), additional: nil)
    }
    // White space inside a quoted local part is part of the address.
    #expect(
      addresses(#"John <"john doe"@example.com>"#)
        == [EmailAddress(name: "John", address: "john doe@example.com")])
    #expect(
      addresses(#""john  doe"@example.com"#) == [EmailAddress(address: "john  doe@example.com")])
    // A quoted-pair inside it is the character itself; the quotes and backslashes go.
    #expect(addresses(#"<"a\"b c"@example.com>"#) == [EmailAddress(address: #"a"b c@example.com"#)])
    #expect(addresses(#""a\\b"@example.com"#) == [EmailAddress(address: #"a\b@example.com"#)])
    // A comma inside it does not end the entry.
    #expect(
      addresses(#""doe, john"@example.com, Two <two@example.com>"#)
        == [
          EmailAddress(address: "doe, john@example.com"),
          EmailAddress(name: "Two", address: "two@example.com"),
        ])
    // White space outside quotes is still removed, around the @ too.
    #expect(addresses("<john @ example.com>") == [EmailAddress(address: "john@example.com")])
    #expect(
      addresses(#"Name < "john doe" @ example . com >"#)
        == [EmailAddress(name: "Name", address: "john doe@example.com")])
    #expect(addresses("john @ example.com") == [])
    // Words without an address are still a name, not an address, quoted or not.
    #expect(addresses(#""John Doe""#) == [])
    #expect(addresses("John Doe") == [])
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
