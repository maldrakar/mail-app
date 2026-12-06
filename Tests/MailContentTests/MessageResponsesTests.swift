import Foundation
import MailModel
import Testing

@testable import MailContent

/// Replies and forwards derived from parsed fixtures, each written by ``MessageWriter`` and read
/// back by ``MessageParser``.
@Suite struct MessageResponsesTests {
  static let me = EmailAddress(name: "Me Myself", address: "me@example.com")
  static let now = Date(timeIntervalSince1970: 1_780_100_000)
  /// The date of the fixtures, `Fri, 29 May 2026 12:00:00 +0000`.
  static let sent = "Fri, 29 May 2026 12:00:00 +0000"
  static let attribution = "On Fri, 29 May 2026 at 12:00 UTC, Alice Example wrote:"

  /// Text for tests whose originals have no HTML: fails when called.
  static func noHTML(_ html: String) -> String {
    Issue.record("HTML rendered for a plain-text original")
    return ""
  }

  static func reply(
    _ fixture: String, all: Bool = false, text: String = "", zoneOffsetMinutes: Int = 0
  ) -> OutgoingMessage {
    MessageResponses.reply(
      to: parse(message(fixture)), all: all, from: me, date: now, text: text,
      zoneOffsetMinutes: zoneOffsetMinutes, htmlText: noHTML)
  }

  static func addresses(_ list: [EmailAddress]) -> [String] { list.map(\.address) }

  static let plainFixture = """
    From: Alice Example <alice@example.com>
    To: Me Myself <me@example.com>, bob@example.org
    Cc: Carol <carol@example.net>
    Subject: Lunch
    Date: \(sent)
    Message-ID: <lunch-1@example.com>
    Content-Type: text/plain; charset=utf-8

    Shall we meet?
    """

  // MARK: - Recipients

  @Test func replyGoesToFromAndReplyToAll() throws {
    let reply = Self.reply(Self.plainFixture)
    #expect(Self.addresses(reply.to) == ["alice@example.com"])
    #expect(reply.cc.isEmpty && reply.bcc.isEmpty)
    #expect(reply.from == Self.me)
    let read = try WriterTest.write(reply)
    WriterTest.expectRoundTrip(reply, read, text: "\n\n\(Self.attribution)\n> Shall we meet?\n")
    #expect(read.parsed.to == [EmailAddress(name: "Alice Example", address: "alice@example.com")])

    let all = Self.reply(Self.plainFixture, all: true)
    #expect(Self.addresses(all.to) == ["alice@example.com", "bob@example.org"])
    #expect(all.cc == [EmailAddress(name: "Carol", address: "carol@example.net")])
    WriterTest.expectRoundTrip(all, try WriterTest.write(all), text: nil)
  }

  @Test func replyToSeveralReplyToAddresses() throws {
    let fixture = """
      From: Alice Example <alice@example.com>
      Reply-To: list@example.org, "Bob B." <bob@example.org>,
       Me Myself <me@example.com>
      To: list@example.org, Dan <dan@example.org>
      Cc: alice@example.com, BOB@EXAMPLE.ORG
      Subject: Plans
      Date: \(Self.sent)
      Message-ID: <plans@example.com>

      Hello list.
      """
    let reply = Self.reply(fixture)
    #expect(Self.addresses(reply.to) == ["list@example.org", "bob@example.org"])
    #expect(reply.to[1].name == "Bob B.")
    #expect(reply.cc.isEmpty)
    let read = try WriterTest.write(reply)
    #expect(read.parsed.to == reply.to)

    // To all: the Reply-To, then To and Cc, each address once, the own address left out.
    let all = Self.reply(fixture, all: true)
    #expect(
      Self.addresses(all.to) == ["list@example.org", "bob@example.org", "dan@example.org"])
    #expect(Self.addresses(all.cc) == ["alice@example.com"])
    let readAll = try WriterTest.write(all)
    #expect(readAll.parsed.to == all.to)
    #expect(readAll.parsed.cc == all.cc)
    #expect(readAll.parsed.headerFields(named: "bcc").isEmpty)
  }

  @Test func ownAddressInAnotherCaseIsRemoved() throws {
    let fixture = """
      From: Alice Example <alice@example.com>
      To: "ME" <ME@Example.COM>, bob@example.org
      Cc: me@EXAMPLE.com, "Bob again" <Bob@Example.org>, carol@example.net,
       "me"@example.com
      Subject: Hi
      Date: \(Self.sent)

      Hi.
      """
    let all = Self.reply(fixture, all: true)
    #expect(Self.addresses(all.to) == ["alice@example.com", "bob@example.org"])
    #expect(Self.addresses(all.cc) == ["carol@example.net"])
    let read = try WriterTest.write(all)
    #expect(Self.addresses(read.parsed.to) == ["alice@example.com", "bob@example.org"])
    #expect(Self.addresses(read.parsed.cc) == ["carol@example.net"])
    #expect(MessageResponses.sameAddress(Self.me, EmailAddress(address: "\"ME\"@example.COM")))
    #expect(!MessageResponses.sameAddress(Self.me, EmailAddress(address: "me@example.org")))
  }

  @Test func replyToOwnMessageGoesToItsRecipients() throws {
    let fixture = """
      From: Me Myself <ME@example.com>
      To: Bob <bob@example.org>, me@example.com
      Cc: Carol <carol@example.net>
      Bcc: secret@example.net
      Subject: Sent by me
      Date: \(Self.sent)
      Message-ID: <mine@example.com>

      My text.
      """
    let reply = Self.reply(fixture)
    #expect(Self.addresses(reply.to) == ["bob@example.org"])
    #expect(reply.cc.isEmpty && reply.bcc.isEmpty)
    let all = Self.reply(fixture, all: true)
    #expect(Self.addresses(all.to) == ["bob@example.org"])
    #expect(Self.addresses(all.cc) == ["carol@example.net"])
    #expect(all.bcc.isEmpty)
    let read = try WriterTest.write(all, options: .init(includesBcc: true))
    #expect(Self.addresses(read.parsed.to) == ["bob@example.org"])
    #expect(read.parsed.headerFields(named: "bcc").isEmpty)
    #expect(
      read.parsed.plainText?.contains("On Fri, 29 May 2026 at 12:00 UTC, Me Myself wrote:") == true)

    // A note to oneself is answered to oneself.
    let note = Self.reply(
      """
      From: me@example.com
      To: Me Myself <me@example.com>
      Subject: Note
      Date: \(Self.sent)

      Remember.
      """, all: true)
    #expect(Self.addresses(note.to) == ["me@example.com"])
    #expect(note.cc.isEmpty)
    _ = try WriterTest.write(note)
  }

  @Test func replyToOwnMessageWithOnlyCcGoesToTheCc() throws {
    let fixture = """
      From: Me Myself <me@example.com>
      Cc: Carol <carol@example.net>, me@example.com
      Subject: Only Cc
      Date: \(Self.sent)

      Text.
      """
    for all in [false, true] {
      let reply = Self.reply(fixture, all: all)
      #expect(Self.addresses(reply.to) == ["carol@example.net"])
      #expect(reply.cc.isEmpty)
      let read = try WriterTest.write(reply)
      #expect(Self.addresses(read.parsed.to) == ["carol@example.net"])
      #expect(read.parsed.cc.isEmpty)
    }
  }

  @Test func quotedLocalPartIsQuotedAgain() throws {
    let fixture = """
      From: "Odd" <"john,doe"@example.com>
      To: me@example.com
      Cc: "x@y"@example.net, "plain"@example.org
      Subject: Odd
      Date: \(Self.sent)

      Hi.
      """
    let parsed = parse(message(fixture))
    // The reader drops the quotes; the writer would refuse the address without them.
    #expect(parsed.from.map(\.address) == ["john,doe@example.com"])
    let all = Self.reply(fixture, all: true)
    #expect(Self.addresses(all.to) == ["\"john,doe\"@example.com"])
    #expect(Self.addresses(all.cc) == ["\"x@y\"@example.net", "plain@example.org"])
    let read = try WriterTest.write(all)
    #expect(read.fieldLines("To").joined().contains("<\"john,doe\"@example.com>"))
    #expect(Self.addresses(read.parsed.to) == ["john,doe@example.com"])
    #expect(Self.addresses(read.parsed.cc) == ["x@y@example.net", "plain@example.org"])
    // What the parser gives back is quoted again the same way.
    #expect(read.parsed.to.map(MessageResponses.writable) == all.to)
  }

  // MARK: - Thread

  @Test func referencesFollowRFC5322() {
    func ids(_ messageID: String?, _ inReplyTo: [String], _ references: [String]) -> (
      [String], [String]
    ) {
      let result = MessageResponses.threadIDs(
        messageID: messageID, inReplyTo: inReplyTo, references: references)
      return (result.inReplyTo, result.references)
    }
    #expect(ids("<c@x>", [], []) == (["c@x"], ["c@x"]))
    #expect(ids("<c@x>", ["b@x"], ["a@x", "b@x"]) == (["c@x"], ["a@x", "b@x", "c@x"]))
    // In-Reply-To with one id stands in for missing References; with two it does not.
    #expect(ids("<c@x>", ["b@x"], []) == (["c@x"], ["b@x", "c@x"]))
    #expect(ids("<c@x>", ["a@x", "b@x"], []) == (["c@x"], ["c@x"]))
    // Without a Message-ID: no In-Reply-To, the References kept.
    #expect(ids(nil, ["b@x"], ["a@x", "b@x"]) == ([], ["a@x", "b@x"]))
    #expect(ids(nil, ["b@x"], []) == ([], ["b@x"]))
    #expect(ids(nil, [], []) == ([], []))
    // A Message-ID with a comment, or without brackets; a malformed one is left out.
    #expect(ids("<c@x> (sent by us)", [], []) == (["c@x"], ["c@x"]))
    #expect(ids("c@x", [], []) == (["c@x"], ["c@x"]))
    #expect(ids("c @ x", [], ["a@x"]) == ([], ["a@x"]))
    let long = String(repeating: "a", count: 2_000) + "@x"
    #expect(ids("<c@x>", [], [long, "b@x"]) == (["c@x"], ["b@x", "c@x"]))
  }

  @Test func replyWithoutMessageID() throws {
    let reply = Self.reply(
      """
      From: Alice Example <alice@example.com>
      To: me@example.com
      Subject: No id
      Date: \(Self.sent)
      In-Reply-To: <b@example.com>
      References: <a@example.com>
       <b@example.com>

      Text.
      """)
    #expect(reply.inReplyTo.isEmpty)
    #expect(reply.references == ["a@example.com", "b@example.com"])
    let read = try WriterTest.write(reply)
    #expect(read.parsed.headerFields(named: "in-reply-to").isEmpty)
    #expect(
      MessageResponses.messageIDs(in: read.parsed.header("references") ?? "") == reply.references)

    let bare = Self.reply("From: alice@example.com\nSubject: x\n\nText.\n")
    #expect(bare.inReplyTo.isEmpty && bare.references.isEmpty)
    let bareRead = try WriterTest.write(bare)
    #expect(bareRead.parsed.headerFields(named: "references").isEmpty)
    #expect(bareRead.parsed.headerFields(named: "in-reply-to").isEmpty)
    #expect(bareRead.parsed.plainText == "\n\nalice@example.com wrote:\n> Text.\n")
  }

  @Test func replyWithInReplyToButNoReferences() throws {
    let reply = Self.reply(
      """
      From: alice@example.com
      Subject: x
      Message-ID: <c@example.com>
      In-Reply-To: <b@example.com>

      Text.
      """)
    #expect(reply.inReplyTo == ["c@example.com"])
    #expect(reply.references == ["b@example.com", "c@example.com"])
    let read = try WriterTest.write(reply)
    #expect(read.parsed.header("in-reply-to") == "<c@example.com>")
    #expect(read.parsed.header("references") == "<b@example.com> <c@example.com>")
  }

  @Test func longReferencesAreKeptAndFolded() throws {
    let earlier = (1...300).map { "<thread-\($0)-0123456789abcdef@example.com>" }
    let reply = Self.reply(
      """
      From: alice@example.com
      To: me@example.com
      Subject: Long thread
      Message-ID: <last@example.com>
      In-Reply-To: <thread-300-0123456789abcdef@example.com>
      References: \(earlier.joined(separator: "\n "))

      Text.
      """)
    #expect(reply.references.count == 301)
    #expect(reply.references.last == "last@example.com")
    let read = try WriterTest.write(reply)
    let lines = read.fieldLines("References")
    #expect(lines.count > 100)
    #expect(lines.allSatisfy { $0.utf8.count <= 78 })
    let ids = MessageResponses.messageIDs(in: read.parsed.header("references") ?? "")
    #expect(ids == reply.references)
    // A reply to that reply carries the whole thread on.
    let next = MessageResponses.reply(
      to: read.parsed, from: WriterTest.alice, date: Self.now, htmlText: Self.noHTML)
    #expect(next.references == ids + [String(read.result.messageID.dropFirst().dropLast())])
  }

  // MARK: - Subjects

  @Test func subjectsGainOnePrefix() throws {
    let replies: [(String, String)] = [
      ("Lunch", "Re: Lunch"),
      ("", "Re: "),
      ("Re: Lunch", "Re: Lunch"),
      ("RE: Lunch", "RE: Lunch"),
      ("re:Lunch", "re:Lunch"),
      ("Re[2]: Lunch", "Re[2]: Lunch"),
      ("Re^3: Lunch", "Re^3: Lunch"),
      ("Re(4): Lunch", "Re(4): Lunch"),
      ("Re (4): Lunch", "Re: Re (4): Lunch"),
      ("Re : Lunch", "Re : Lunch"),
      ("AW: Mittagessen", "AW: Mittagessen"),
      ("SV: Lunsj", "SV: Lunsj"),
      ("Antw: Lunch", "Antw: Lunch"),
      ("Отв: Обед", "Отв: Обед"),
      ("回复：午饭", "回复：午饭"),
      ("[team] Re: Lunch", "[team] Re: Lunch"),
      ("[team] [x] RE: Lunch", "[team] [x] RE: Lunch"),
      ("[team] Lunch", "Re: [team] Lunch"),
      ("Fwd: Lunch", "Re: Fwd: Lunch"),
      ("Regarding: Lunch", "Re: Regarding: Lunch"),
      ("Re Lunch", "Re: Re Lunch"),
      ("Re[: Lunch", "Re: Re[: Lunch"),
      ("  Lunch  ", "Re: Lunch"),
    ]
    for (subject, expected) in replies {
      #expect(MessageResponses.replySubject(subject) == expected, "\(subject)")
    }
    let forwards: [(String, String)] = [
      ("Lunch", "Fwd: Lunch"),
      ("Fwd: Lunch", "Fwd: Lunch"),
      ("FW: Lunch", "FW: Lunch"),
      ("WG: Mittagessen", "WG: Mittagessen"),
      ("TR: Déjeuner", "TR: Déjeuner"),
      ("Пересл: Обед", "Пересл: Обед"),
      ("[team] Fwd: Lunch", "[team] Fwd: Lunch"),
      ("Re: Lunch", "Fwd: Re: Lunch"),
    ]
    for (subject, expected) in forwards {
      #expect(MessageResponses.forwardSubject(subject) == expected, "\(subject)")
    }
  }

  @Test func nonASCIINamesAndSubjects() throws {
    let fixture = """
      From: =?UTF-8?B?SsO8cmdlbiBNw7xsbGVy?= <juergen@example.de>
      To: =?UTF-8?Q?=D0=90=D0=BD=D0=BD=D0=B0?= <me@example.com>,
       =?UTF-8?B?5p2O5Zub?= <li@example.cn>
      Subject: =?UTF-8?B?R3LDvMOfZSBhdXMgS8O2bG4=?=
      Date: \(Self.sent)
      Message-ID: <gruss@example.de>
      Content-Type: text/plain; charset=utf-8
      Content-Transfer-Encoding: 8bit

      Schöne Grüße, Привет, 你好.
      """
    let all = Self.reply(fixture, all: true)
    #expect(all.subject == "Re: Grüße aus Köln")
    #expect(
      all.to == [
        EmailAddress(name: "Jürgen Müller", address: "juergen@example.de"),
        EmailAddress(name: "李四", address: "li@example.cn"),
      ])
    let read = try WriterTest.write(all)
    #expect(!read.result.needsSMTPUTF8)
    #expect(read.parsed.subject == "Re: Grüße aus Köln")
    #expect(read.parsed.to == all.to)
    #expect(
      read.parsed.plainText
        == "\n\nOn Fri, 29 May 2026 at 12:00 UTC, Jürgen Müller wrote:\n> Schöne Grüße, Привет, 你好.\n"
    )

    let forward = MessageResponses.forward(
      parse(message(fixture)), from: Self.me, date: Self.now, htmlText: Self.noHTML)
    #expect(forward.subject == "Fwd: Grüße aus Köln")
    let forwardRead = try WriterTest.write(forward)
    #expect(forwardRead.parsed.subject == "Fwd: Grüße aus Köln")
    #expect(
      forwardRead.parsed.plainText?.contains(
        "From: Jürgen Müller <juergen@example.de>\nDate: Fri, 29 May 2026 at 12:00 UTC\n"
          + "Subject: Grüße aus Köln\nTo: Анна <me@example.com>, 李四 <li@example.cn>\n") == true)
  }

  // MARK: - Quotes

  @Test func quotesGoOneLevelDeeperAndReadBack() throws {
    let fixture = """
      From: Alice Example <alice@example.com>
      To: me@example.com
      Subject: Thread
      Date: \(Self.sent)
      Message-ID: <thread@example.com>

      My answer.
      > earlier
      >> older
      > > spaced
      >tight
      >\u{20}

      --\u{20}
      end
      """
    let reply = Self.reply(fixture, text: "Agreed.\n\n")
    #expect(
      reply.text == """
        Agreed.

        \(Self.attribution)
        > My answer.
        >> earlier
        >>> older
        >>> spaced
        >> tight
        >>
        >
        > --\u{20}
        > end
        """)
    let read = try WriterTest.write(reply)
    let expected = """
      Agreed.

      \(Self.attribution)
      > My answer.
      >> earlier
      >>> older
      >>> spaced
      >> tight
      >>\u{20}
      >\u{20}
      > --\u{20}
      > end

      """
    #expect(read.parsed.plainText == expected)
    // The writer marks the depth as a run of `>`, never `> >`.
    #expect(read.string.contains("\r\n>>> older\r\n>>> spaced\r\n>> tight\r\n>>\r\n>\r\n"))

    // Replying to the reply: one level deeper again, and the final line break the reader adds
    // is not quoted as an empty line.
    let next = MessageResponses.reply(
      to: read.parsed, from: WriterTest.alice, date: Self.now, htmlText: Self.noHTML)
    #expect(next.text.hasSuffix("\n>> end"))
    let nextRead = try WriterTest.write(next)
    let lines = nextRead.parsed.plainText?.split(separator: "\n", omittingEmptySubsequences: false)
    #expect(lines?.contains(">>>> older") == true)
    #expect(lines?.contains("> \(Self.attribution)") == true)
    #expect(lines.map { Array($0.suffix(2)) } == [">> end", ""])
  }

  @Test func flowedOriginalIsUnfoldedThenQuoted() throws {
    let long =
      "This paragraph was wrapped by its sender at soft breaks, and it is long enough "
      + "that the reply wraps it again at its new depth."
    let words = long.split(separator: " ")
    var body = ""
    for (index, word) in words.enumerated() {
      body += word + (index == words.count - 1 ? "\n" : (index % 4 == 3 ? " \n" : " "))
    }
    body += "> A quoted paragraph \n> that continues.\n>> Deeper.\n Stuffed line.\n"
    let fixture =
      "From: Alice Example <alice@example.com>\nSubject: Flowed\nDate: \(Self.sent)\n"
      + "Content-Type: text/plain; charset=utf-8; format=flowed\n\n" + body
    let reply = Self.reply(fixture)
    #expect(
      reply.text
        == "\n\n\(Self.attribution)\n> \(long)\n>> A quoted paragraph that continues.\n"
        + ">>> Deeper.\n> Stuffed line.")
    let read = try WriterTest.write(reply)
    #expect(read.parsed.plainText == WriterTest.readBack(reply.text))
    // Written again with soft breaks at the new depth.
    #expect(read.string.contains(" \r\n> "))

    // DelSp=yes: the space before a soft break is not text.
    let delsp =
      "From: alice@example.com\nSubject: x\nDate: \(Self.sent)\n"
      + "Content-Type: text/plain; format=flowed; delsp=yes\n\nOne wo \nrd.\n"
    #expect(Self.reply(delsp).text.hasSuffix("wrote:\n> One word."))
  }

  @Test func htmlOnlyOriginalIsQuotedFromItsText() throws {
    let fixture = """
      From: Alice Example <alice@example.com>
      Subject: News
      Date: \(Self.sent)
      Content-Type: text/html; charset=utf-8

      <html><body><p>Hello <b>there</b>.</p><script>alert(1)</script>\
      <p>Second &amp; last.</p><img src="https://tracker.example/p.gif"></body></html>
      """
    var rendered: [String] = []
    let reply = MessageResponses.reply(
      to: parse(message(fixture)), from: Self.me, date: Self.now
    ) { html in
      rendered.append(html)
      return RoughText.extract(html.replacingOccurrences(of: "</p>", with: "</p>\n"))
    }
    #expect(rendered.count == 1)
    // The renderer is given the sanitised HTML: no script, no remote image.
    #expect(rendered.first?.contains("script") == false)
    #expect(rendered.first?.contains("tracker.example") == false)
    #expect(reply.text == "\n\n\(Self.attribution)\n> Hello there.\n> Second & last.")
    let read = try WriterTest.write(reply)
    #expect(read.parsed.html == nil)
    #expect(read.parsed.plainText == WriterTest.readBack(reply.text))
  }

  @Test func fromAndDotLinesSurvive() throws {
    let fixture = """
      From: Alice Example <alice@example.com>
      To: me@example.com
      Subject: Lines
      Date: \(Self.sent)

      From here on.
      .
      ..
      >From mbox.
      """
    let reply = Self.reply(fixture)
    #expect(reply.text.hasSuffix("wrote:\n> From here on.\n> .\n> ..\n>> From mbox."))
    let read = try WriterTest.write(reply)
    #expect(read.parsed.plainText == WriterTest.readBack(reply.text))

    let forward = MessageResponses.forward(
      parse(message(fixture)), from: Self.me, date: Self.now, htmlText: Self.noHTML)
    #expect(forward.text.hasSuffix("\n\nFrom here on.\n.\n..\n> From mbox."))
    let forwardRead = try WriterTest.write(forward)
    #expect(forwardRead.parsed.plainText == WriterTest.readBack(forward.text))
    // Space-stuffed on the wire; the dots are left for the SMTP client to stuff.
    #expect(forwardRead.string.contains("\r\n From here on.\r\n.\r\n..\r\n> From mbox.\r\n"))
  }

  @Test func attributionAndDates() {
    let date = Date(timeIntervalSince1970: 1_780_056_000)
    #expect(
      MessageResponses.dateText(date, zoneOffsetMinutes: 0) == "Fri, 29 May 2026 at 12:00 UTC")
    #expect(
      MessageResponses.dateText(date, zoneOffsetMinutes: 13 * 60 + 30)
        == "Sat, 30 May 2026 at 01:30 +1330")
    #expect(
      MessageResponses.dateText(date, zoneOffsetMinutes: -(12 * 60 + 15))
        == "Thu, 28 May 2026 at 23:45 -1215")
    #expect(
      MessageResponses.dateText(date, zoneOffsetMinutes: 5_000) == "Fri, 29 May 2026 at 12:00 UTC")
    #expect(
      MessageResponses.dateText(Date(timeIntervalSince1970: -0.5), zoneOffsetMinutes: 0)
        == "Wed, 31 Dec 1969 at 23:59 UTC")
    #expect(
      MessageResponses.dateText(Date(timeIntervalSince1970: 951_782_400), zoneOffsetMinutes: 0)
        == "Tue, 29 Feb 2000 at 00:00 UTC")
    for days in stride(from: -719_000, through: 2_000_000, by: 997) {
      let (year, month, day) = MessageResponses.civil(fromDays: days)
      #expect(MessageDate.daysFromCivil(year: year, month: month, day: day) == days)
    }
    let alice = EmailAddress(name: " ", address: "alice@example.com")
    #expect(
      MessageResponses.attribution(sender: alice, date: nil, zoneOffsetMinutes: 0)
        == "alice@example.com wrote:")
    #expect(
      MessageResponses.attribution(sender: nil, date: date, zoneOffsetMinutes: 60)
        == "On Fri, 29 May 2026 at 13:00 +0100, the sender wrote:")
    #expect(Self.reply(Self.plainFixture, zoneOffsetMinutes: 60).text.contains("13:00 +0100"))
  }

  // MARK: - Forward

  @Test func forwardCarriesAttachmentsAndNestedMessage() throws {
    let pdf = Data((0..<300).map { UInt8(($0 * 7) % 256) })
    let png = Data((0..<200).map { UInt8(255 - $0 % 256) })
    let fixture = """
      From: Alice Example <alice@example.com>
      To: Me Myself <me@example.com>, bob@example.org
      Cc: Carol <carol@example.net>
      Bcc: hidden@example.net
      Subject: Report
      Date: \(Self.sent)
      Message-ID: <report-1@example.com>
      MIME-Version: 1.0
      Content-Type: multipart/mixed; boundary="outer"

      --outer
      Content-Type: text/plain; charset=utf-8

      See attached.
      >From the archive.
      --outer
      Content-Type: application/pdf; name="report.pdf"
      Content-Disposition: attachment; filename="report.pdf"
      Content-Transfer-Encoding: base64

      \(pdf.base64EncodedString())
      --outer
      Content-Type: message/rfc822; name="Photo from Dave"

      From: Dave <dave@example.com>
      Subject: Photo
      Date: \(Self.sent)
      Content-Type: multipart/mixed; boundary="inner"

      --inner
      Content-Type: text/plain

      Here is the photo.
      --inner
      Content-Type: image/png; name="photo.png"
      Content-Disposition: attachment; filename="photo.png"
      Content-Transfer-Encoding: base64

      \(png.base64EncodedString())
      --inner--
      --outer
      Content-Type: application/x-unknown; name="../../etc/odd\u{7}name.bin"
      Content-Transfer-Encoding: base64

      AAEC
      --outer--
      """
    let original = parse(message(fixture))
    #expect(original.attachments.count == 3)
    var asked: [String] = []
    let forward = MessageResponses.forward(
      original, from: Self.me, date: Self.now, text: "FYI.\n", htmlText: Self.noHTML
    ) { part in
      asked.append(part.mediaType)
      return .data(part.decodedData())
    }
    #expect(asked == ["application/pdf", "message/rfc822", "application/x-unknown"])
    #expect(forward.subject == "Fwd: Report")
    #expect(forward.to.isEmpty && forward.cc.isEmpty && forward.bcc.isEmpty)
    #expect(forward.inReplyTo.isEmpty && forward.references.isEmpty)
    #expect(
      forward.text == """
        FYI.

        ---------- Forwarded message ----------
        From: Alice Example <alice@example.com>
        Date: Fri, 29 May 2026 at 12:00 UTC
        Subject: Report
        To: Me Myself <me@example.com>, bob@example.org
        Cc: Carol <carol@example.net>

        See attached.
        > From the archive.
        """)
    #expect(
      forward.attachments.map(\.fileName) == [
        "report.pdf", "Photo from Dave.eml", "odd" + "name.bin",
      ])
    #expect(
      forward.attachments.map(\.mediaType)
        == ["application/pdf", "application/octet-stream", "application/x-unknown"])

    let read = try WriterTest.write(forward.withRecipient(WriterTest.bob))
    #expect(read.parsed.plainText == WriterTest.readBack(forward.text))
    let parts = read.parsed.attachments
    #expect(parts.map(\.fileName) == ["report.pdf", "Photo from Dave.eml", "oddname.bin"])
    #expect(parts[0].decodedData() == pdf)
    #expect(parts[1].decodedData() == original.attachments[1].decodedData())
    #expect(parts[2].decodedData() == Data([0, 1, 2]))
    // The attached message holds its own attachment, the same bytes.
    let nested = parse(parts[1].decodedData())
    #expect(nested.subject == "Photo")
    #expect(nested.plainText == "Here is the photo.")
    #expect(nested.attachments.map(\.fileName) == ["photo.png"])
    #expect(nested.attachments.first?.decodedData() == png)
  }

  @Test func forwardOfHTMLOnlyWithoutDateOrRecipients() throws {
    let fixture = """
      From: Alice Example <alice@example.com>
      Subject: Fwd: Old news
      Content-Type: text/html

      <p>One</p><blockquote><p>Two</p></blockquote>
      """
    let forward = MessageResponses.forward(
      parse(message(fixture)), from: Self.me, date: Self.now
    ) { html in
      RoughText.extract(html.replacingOccurrences(of: "</p>", with: "</p>\n"))
    }
    #expect(forward.subject == "Fwd: Old news")
    #expect(
      forward.text
        == "\n\n---------- Forwarded message ----------\nFrom: Alice Example <alice@example.com>\n"
        + "Subject: Fwd: Old news\n\nOne\nTwo")
    let read = try WriterTest.write(forward.withRecipient(WriterTest.bob))
    #expect(read.parsed.plainText == WriterTest.readBack(forward.text))
  }

  // MARK: - Review fixes

  /// A Message-ID that the writer cannot write gives no In-Reply-To; the earlier ids stay.
  @Test func malformedMessageIDIsLeftOut() throws {
    let long = "<" + String(repeating: "a", count: 1_200) + "@x>"
    for id in ["<ab\u{01}c@x>", long] {
      let reply = Self.reply(
        """
        From: Alice Example <alice@example.com>
        To: me@example.com
        Subject: Bad id
        Date: \(Self.sent)
        Message-ID: \(id)
        References: <a@example.com> <b@example.com>

        Text.
        """)
      #expect(reply.inReplyTo.isEmpty)
      #expect(reply.references == ["a@example.com", "b@example.com"])
      let read = try WriterTest.write(reply)
      #expect(read.parsed.headerFields(named: "in-reply-to").isEmpty)
      #expect(read.parsed.header("references") == "<a@example.com> <b@example.com>")
    }
  }

  /// White space inside a quoted local part is kept, so the reply goes to the same mailbox.
  @Test func quotedLocalPartWithSpaceIsTheSameMailbox() throws {
    let reply = Self.reply(
      """
      From: John <"john doe"@example.com>
      To: me@example.com
      Subject: Space
      Date: \(Self.sent)

      Hi.
      """, all: true)
    #expect(Self.addresses(reply.to) == ["\"john doe\"@example.com"])
    let read = try WriterTest.write(reply)
    #expect(read.fieldLines("To").joined().contains("<\"john doe\"@example.com>"))
    #expect(read.parsed.to == [EmailAddress(name: "John", address: "john doe@example.com")])
    #expect(read.parsed.to.map(MessageResponses.writable) == reply.to)

    // An identity with such a local part is removed as itself, and is not `me@example.com`.
    let identity = EmailAddress(name: "M E", address: "\"m e\"@example.com")
    let all = MessageResponses.reply(
      to: parse(
        message(
          """
          From: Alice Example <alice@example.com>
          To: "m e"@example.com, bob@example.org
          Cc: me@example.com
          Subject: Space
          Date: \(Self.sent)

          Hi.
          """)), all: true, from: identity, date: Self.now, htmlText: Self.noHTML)
    #expect(Self.addresses(all.to) == ["alice@example.com", "bob@example.org"])
    #expect(Self.addresses(all.cc) == ["me@example.com"])
    let readAll = try WriterTest.write(all)
    #expect(Self.addresses(readAll.parsed.to) == ["alice@example.com", "bob@example.org"])
    #expect(Self.addresses(readAll.parsed.cc) == ["me@example.com"])
    #expect(readAll.parsed.from == [EmailAddress(name: "M E", address: "m e@example.com")])
  }

  /// Many addresses, many of them listed again: each once, in order, the own address left out.
  @Test func manyRecipientsAreEachKeptOnce() {
    let to = (0..<5_000).map { index in
      EmailAddress(address: (index % 2 == 0 ? "User" : "user") + "\(index % 2_500)@example.com")
    }
    let cc = (2_000..<3_000).map { EmailAddress(address: "user\($0)@Example.com") } + [Self.me]
    let result = MessageResponses.replyRecipients(
      from: [WriterTest.alice], replyTo: [], to: to, cc: cc, all: true, identity: Self.me)
    #expect(
      Self.addresses(result.to)
        == ["alice@example.com"]
        + (0..<2_500).map { ($0 % 2 == 0 ? "User" : "user") + "\($0)@example.com" })
    #expect(Self.addresses(result.cc) == (2_500..<3_000).map { "user\($0)@Example.com" })
  }

  /// Line breaks and control characters in decoded header text become single spaces.
  @Test func controlCharactersInHeaderTextBecomeSpaces() throws {
    func encoded(_ text: String) -> String {
      "=?utf-8?B?" + Data(text.utf8).base64EncodedString() + "?="
    }
    let fixture = """
      From: \(encoded("Alice\r\n\u{01}Bcc: evil@x")) <alice@example.com>
      To: \(encoded("Bob\nBcc: evil@x")) <bob@example.org>, me@example.com
      Subject: \(encoded("Hi\r\nBcc: evil@x"))
      Date: \(Self.sent)
      Message-ID: <hi@example.com>

      Text.
      """
    let parsed = parse(message(fixture))
    #expect(parsed.subject == "Hi\r\nBcc: evil@x")
    #expect(parsed.from.first?.name == "Alice\r\n\u{01}Bcc: evil@x")

    let reply = Self.reply(fixture, all: true)
    #expect(reply.subject == "Re: Hi Bcc: evil@x")
    #expect(reply.to.map(\.name) == ["Alice Bcc: evil@x", "Bob Bcc: evil@x"])
    #expect(
      reply.text.hasPrefix("\n\nOn Fri, 29 May 2026 at 12:00 UTC, Alice Bcc: evil@x wrote:\n"))
    let read = try WriterTest.write(reply)
    #expect(read.parsed.headerFields(named: "bcc").isEmpty)
    #expect(read.parsed.subject == "Re: Hi Bcc: evil@x")
    #expect(Self.addresses(read.parsed.to) == ["alice@example.com", "bob@example.org"])

    let forward = MessageResponses.forward(
      parsed, from: Self.me, date: Self.now, htmlText: Self.noHTML)
    #expect(forward.subject == "Fwd: Hi Bcc: evil@x")
    #expect(forward.text.contains("\nFrom: Alice Bcc: evil@x <alice@example.com>\n"))
    #expect(forward.text.contains("\nSubject: Hi Bcc: evil@x\n"))
    let readForward = try WriterTest.write(forward.withRecipient(WriterTest.bob))
    #expect(readForward.parsed.headerFields(named: "bcc").isEmpty)
    #expect(readForward.parsed.plainText == WriterTest.readBack(forward.text))

    #expect(MessageResponses.singleLine("a\r\n\r\n\u{7F}b\u{2028}c\td") == "a b c d")
  }

  @Test func referencesSkipCommentsDuplicatesAndSpaces() throws {
    #expect(
      MessageResponses.messageIDs(in: "<a@x> (comment <evil@x> (nested \\) <evil2@x>)) <b@x>")
        == ["a@x", "b@x"])
    #expect(MessageResponses.messageIDs(in: "< a b@x >") == ["a b@x"])
    let ids = MessageResponses.threadIDs(
      messageID: "<b@x>", inReplyTo: ["a@x"], references: ["a@x", "a b@x", "b@x"])
    #expect(ids.inReplyTo == ["b@x"])
    #expect(ids.references == ["a@x", "b@x"])

    let reply = Self.reply(
      """
      From: alice@example.com
      To: me@example.com
      Subject: Thread
      Message-ID: <b@example.com>
      In-Reply-To: <a@example.com>
      References: <a@example.com> (comment <evil@example.com>) <a b@example.com>
       <b@example.com>

      Text.
      """)
    #expect(reply.inReplyTo == ["b@example.com"])
    #expect(reply.references == ["a@example.com", "b@example.com"])
    let read = try WriterTest.write(reply)
    #expect(read.parsed.header("references") == "<a@example.com> <b@example.com>")
  }

  @Test func wordingIsTheCallers() throws {
    let wording = MessageResponses.Wording(
      attribution: "Le {date}, {sender} a écrit :", attributionWithoutDate: "{sender} a écrit :",
      attributionWithoutSender: "Le {date}, l’expéditeur a écrit :",
      attributionWithoutSenderOrDate: "L’expéditeur a écrit :",
      forwardHeading: "---- Message transféré ----", from: "De", date: "Date",
      subject: "Objet", to: "À", cc: "Cc")
    let original = parse(message(Self.plainFixture))
    let reply = MessageResponses.reply(
      to: original, from: Self.me, date: Self.now, wording: wording, htmlText: Self.noHTML)
    #expect(
      reply.text
        == "\n\nLe Fri, 29 May 2026 at 12:00 UTC, Alice Example a écrit :\n> Shall we meet?")
    let forward = MessageResponses.forward(
      original, from: Self.me, date: Self.now, wording: wording, htmlText: Self.noHTML)
    #expect(
      forward.text
        == "\n\n---- Message transféré ----\nDe: Alice Example <alice@example.com>\n"
        + "Date: Fri, 29 May 2026 at 12:00 UTC\nObjet: Lunch\n"
        + "À: Me Myself <me@example.com>, bob@example.org\nCc: Carol <carol@example.net>\n\n"
        + "Shall we meet?")
    _ = try WriterTest.write(reply)

    // Placeholders are filled once: a name holding one stays as it is.
    let odd = EmailAddress(name: "{date} {sender} {x", address: "odd@example.com")
    #expect(
      MessageResponses.attribution(sender: odd, date: nil, zoneOffsetMinutes: 0, wording: wording)
        == "{date} {sender} {x a écrit :")
    #expect(
      MessageResponses.attribution(sender: nil, date: nil, zoneOffsetMinutes: 0, wording: wording)
        == "L’expéditeur a écrit :")
    #expect(
      MessageResponses.attribution(sender: odd, date: nil, zoneOffsetMinutes: 0)
        == "{date} {sender} {x wrote:")
  }
}

extension OutgoingMessage {
  /// The message with `address` as its only To (a derived forward has none).
  fileprivate func withRecipient(_ address: EmailAddress) -> OutgoingMessage {
    var copy = self
    copy.to = [address]
    return copy
  }
}
