import Foundation
import MailModel
import Testing

@testable import MailContent

#if canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Messages written by ``MessageWriter`` and read back by ``MessageParser``: the same header
/// values, text and attachment bytes.
@Suite struct MessageWriterTests {
  typealias T = WriterTest

  @Test func plainMessageIsExactlyAsExpected() throws {
    let message = T.message(
      subject: "Lunch", messageID: "lunch-1@example.com", text: "Shall we meet at noon?\n")
    let read = try T.write(message)
    #expect(
      read.string == """
        Date: Thu, 28 May 2026 20:26:40 +0000\r
        From: Alice Example <alice@example.com>\r
        To: bob@example.org\r
        Subject: Lunch\r
        Message-ID: <lunch-1@example.com>\r
        MIME-Version: 1.0\r
        Content-Type: text/plain; charset=utf-8; format=flowed; delsp=no\r
        Content-Transfer-Encoding: 7bit\r
        \r
        Shall we meet at noon?\r

        """)
    #expect(read.result.messageID == "<lunch-1@example.com>")
    #expect(read.result.textTransferEncoding == .sevenBit)
    #expect(!read.result.needsSMTPUTF8)
    #expect(!read.result.contains8BitBytes)
    #expect(
      read.result
        == WrittenMessage(
          messageID: "<lunch-1@example.com>", byteCount: Int64(read.data.count),
          needsSMTPUTF8: false, contains8BitBytes: false, textTransferEncoding: .sevenBit))
    T.expectRoundTrip(message, read)
  }

  /// The contract of ``OutgoingMessage/text``: a line's leading run of `>` is its quote level,
  /// so an unquoted line cannot start with `>`.
  @Test func aLeadingRunOfQuoteMarksIsAlwaysAQuoteLevel() throws {
    let message = T.message(text: ">x\n>>  y\n=> z\n")
    let read = try T.write(message)
    T.expectRoundTrip(message, read, text: "> x\n>>  y\n=> z\n")
    #expect(read.string.hasSuffix("\r\n\r\n> x\r\n>>  y\r\n=> z\r\n"))
  }

  @Test func nonASCIISubjectAndDisplayNames() throws {
    let message = T.message(
      from: EmailAddress(name: "José Müller", address: "jose@example.com"),
      to: [
        EmailAddress(name: "山田 太郎", address: "taro@example.jp"),
        EmailAddress(name: "Zoë 🙂", address: "zoe@example.com"),
        EmailAddress(name: "Иван Петров", address: "ivan@example.ru"),
      ],
      cc: [EmailAddress(name: "  Spaced  Out  ", address: "spaced@example.com")],
      subject: "Grüße aus Köln — 日本語のテキスト 👨‍👩‍👧")
    let read = try T.write(message)
    T.expectRoundTrip(message, read)
    #expect(!read.result.needsSMTPUTF8)
    #expect(!read.result.contains8BitBytes)
    for line in read.headerLines { #expect(line.utf8.count <= 78, "\(line)") }
  }

  /// A subject long enough for several encoded-words, with multi-byte characters and grapheme
  /// clusters falling at the words' ends: every word is at most 75 characters and decodes on
  /// its own to whole characters (a decoder that does not join words still shows it right).
  @Test(arguments: [
    String(repeating: "Привет, мир! ", count: 12),
    String(repeating: "日本語のテキスト", count: 20),
    String(repeating: "👨‍👩‍👧🙂🇺🇦é", count: 15),
    String(repeating: "a", count: 9) + String(repeating: "€", count: 60),
    "Re: " + String(repeating: "Ünïcödé ", count: 30),
  ])
  func longSubjectSplitsBetweenCharacters(subject: String) throws {
    let message = T.message(subject: subject)
    let read = try T.write(message)
    T.expectRoundTrip(message, read)
    let lines = read.fieldLines("Subject")
    #expect(lines.count > 1)
    for line in lines { #expect(line.utf8.count <= 78, "\(line)") }
    let words = T.encodedWords(lines.joined())
    #expect(words.count > 1)
    var joined = ""
    for word in words {
      #expect(word.utf8.count <= 75)
      let decoded = HeaderText.decode(Array(word.utf8))
      #expect(decoded != word, "\(word) does not decode alone")
      joined += decoded
    }
    #expect(joined == subject.trimmingCharacters(in: .whitespaces))
    #expect(
      words.map { HeaderText.decode(Array($0.utf8)).count }.reduce(0, +)
        == joined.count, "a character split between words")
  }

  @Test func displayNamesWithSpecials() throws {
    let names = [
      "Smith, John", "\"Quoted\" Name", "Back\\slash", "a (not a comment) b", "Dr. Who",
      "<angle>", "semi;colon", "at@sign", "=?utf-8?q?not_encoded?=", "Müller, \"Hans\" \\ Jr.",
      "O'Brien", "tab\there", "x", String(repeating: "Long Name ", count: 12),
      String(repeating: "x", count: 90),
    ]
    let to = names.enumerated().map {
      EmailAddress(name: $0.element, address: "person\($0.offset)@example.com")
    }
    let message = T.message(to: to)
    let read = try T.write(message)
    T.expectRoundTrip(message, read)
    let toLines = read.fieldLines("To")
    #expect(toLines.allSatisfy { $0.utf8.count <= 78 }, "\(toLines)")
    #expect(toLines.joined().contains("\"Smith, John\" <person0@example.com>"))
    #expect(toLines.joined().contains("\"\\\"Quoted\\\" Name\" <person1@example.com>"))
    #expect(toLines.joined().contains("\"Back\\\\slash\" <person2@example.com>"))
    #expect(toLines.joined().contains("x <person12@example.com>"))
  }

  @Test func attachmentsWithNamesOfEveryKind() throws {
    let longName = String(repeating: "Отчёт о проделанной работе ", count: 8) + "final.pdf"
    let longASCII = String(repeating: "quarterly-report-", count: 12) + "v2.xlsx"
    let attachments = [
      OutgoingAttachment(
        source: .data(Data("plain".utf8)), fileName: "notes.txt",
        mediaType: "text/plain"),
      OutgoingAttachment(
        source: .data(Data((0..<1_000).map { UInt8($0 % 256) })),
        fileName: "Отчёт за 2026 год.pdf", mediaType: "application/pdf"),
      OutgoingAttachment(
        source: .data(Data([1, 2, 3])), fileName: longName,
        mediaType: "application/pdf"),
      OutgoingAttachment(
        source: .data(Data(count: 57)), fileName: longASCII,
        mediaType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"),
      OutgoingAttachment(
        source: .data(Data([0xFF])), fileName: "say \"hi\" \\ there.bin",
        mediaType: "Application/Octet-Stream"),
      OutgoingAttachment(
        source: .data(Data()), fileName: "empty.dat",
        mediaType: "application/octet-stream"),
      OutgoingAttachment(
        source: .data(Data(count: 58)), fileName: "写真 🙂.jpg",
        mediaType: "image/jpeg"),
      OutgoingAttachment(
        source: .data(Data("x".utf8)), fileName: "",
        mediaType: "application/octet-stream"),
      OutgoingAttachment(
        source: .data(Data("y".utf8)), fileName: "=?utf-8?q?trap?=.txt",
        mediaType: "text/plain"),
    ]
    let message = T.message(text: "See the attached files.\n", attachments: attachments)
    let read = try T.write(message)
    T.expectRoundTrip(message, read)
    #expect(
      read.parsed.headerFields(named: "Content-Type").first?.text.hasPrefix(
        "multipart/mixed;") == true)
    // Base64 in lines of 76 characters.
    let lines = read.string.components(separatedBy: "\r\n")
    #expect(!lines.contains { $0.count > 76 && !$0.contains(":") && !$0.hasPrefix(" ") })
    let headerish = lines.filter { $0.hasPrefix("Content-") || $0.hasPrefix(" ") }
    // Header lines keep to 78 characters where they can: a media type is not folded inside.
    for line in headerish where !line.contains("spreadsheetml") {
      #expect(line.utf8.count <= 78, "\(line)")
    }
    // The long names go in RFC 2231 sections.
    #expect(read.string.contains("filename*0*=UTF-8''"))
    #expect(read.string.contains(" filename*1*="))
  }

  /// The `name=` parameter that clients reading only the old form use gives the same name:
  /// read with the Content-Disposition fields removed, every attachment keeps its name.
  @Test func nameParameterAloneGivesTheSameName() throws {
    let names = [
      "notes.txt", "Отчёт за 2026 год.pdf", String(repeating: "長いファイル名", count: 20) + ".txt",
      "say \"hi\".bin", String(repeating: "a", count: 120) + ".txt",
    ]
    let message = T.message(
      attachments: names.map {
        OutgoingAttachment(source: .data(Data("x".utf8)), fileName: $0, mediaType: "text/plain")
      })
    let read = try T.write(message)
    T.expectRoundTrip(message, read)
    var kept: [String] = []
    var skipping = false
    for line in read.string.components(separatedBy: "\r\n") {
      if line.hasPrefix("Content-Disposition:") {
        skipping = true
        continue
      }
      if skipping, line.hasPrefix(" ") { continue }
      skipping = false
      kept.append(line)
    }
    let withoutDisposition = MessageParser().parse(Data(kept.joined(separator: "\r\n").utf8))
    #expect(withoutDisposition.attachments.map(\.fileName) == names)
    // Our parser yields the name once, from the Content-Disposition.
    #expect(read.parsed.attachments.map(\.fileName) == names)
  }

  @Test func attachmentFromAFile() throws {
    let directory = try T.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("photo.PNG")
    let bytes = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) })
    try bytes.write(to: file)
    let attachment = OutgoingAttachment(file: file)
    #expect(attachment.fileName == "photo.PNG")
    #expect(attachment.mediaType == "image/png")
    let message = T.message(attachments: [attachment])
    let read = try T.write(message)
    T.expectRoundTrip(message, read)
    #expect(read.parsed.attachments.first?.decodedData() == bytes)
  }

  @Test func textLinesThatNeedCare() throws {
    // Lines with spaces at their ends are built, not written as literals.
    let lines = [
      ".", ".starts with a dot", "..two dots", "From the start of a line", ">From quoted",
      "> quoted once", ">> quoted twice", ">>> quoted three times", " one leading space",
      "   three leading spaces", "trailing spaces are dropped   ", "-- ", "Alice", "From", "",
      "Fromage is not From",
    ]
    let text = lines.map { $0 + "\n" }.joined()
    var expectedLines = lines
    expectedLines[4] = "> From quoted"
    expectedLines[10] = "trailing spaces are dropped"
    let expected = expectedLines.map { $0 + "\n" }.joined()
    for encoding in [MessageWriter.TextEncoding.eightBit, .quotedPrintable] {
      let message = T.message(text: text)
      let read = try T.write(message, options: .init(textEncoding: encoding))
      T.expectRoundTrip(message, read, text: expected)
      #expect(read.result.textTransferEncoding == .sevenBit)
      // Space-stuffed as RFC 3676 4.4 asks; dots left to SMTP.
      let body = read.string.components(separatedBy: "\r\n\r\n").dropFirst().joined(
        separator: "\r\n\r\n")
      #expect(body.contains("\r\n From the start of a line\r\n"))
      #expect(body.contains("\r\n> From quoted\r\n"))
      #expect(body.contains("\r\n  one leading space\r\n"))
      #expect(body.contains("\r\n.starts with a dot\r\n"))
      #expect(body.contains("\r\n-- \r\nAlice\r\n"))
      #expect(body.contains("\r\nFrom\r\n"))
    }
  }

  @Test func emptyBodyAndBodyWithoutFinalLineBreak() throws {
    let empty = T.message(text: "")
    let readEmpty = try T.write(empty)
    T.expectRoundTrip(empty, readEmpty, text: "")
    #expect(readEmpty.string.hasSuffix("Content-Transfer-Encoding: 7bit\r\n\r\n"))

    let unterminated = T.message(text: "No line break at the end")
    let read = try T.write(unterminated)
    // The parser cannot tell a last line without a line break: every written line has one.
    T.expectRoundTrip(unterminated, read, text: "No line break at the end\n")
    #expect(read.string.hasSuffix("\r\n\r\nNo line break at the end\r\n"))

    let mixedBreaks = T.message(text: "one\rtwo\r\nthree\n\nfive\r")
    let readMixed = try T.write(mixedBreaks)
    T.expectRoundTrip(mixedBreaks, readMixed, text: "one\ntwo\nthree\n\nfive\n")
    #expect(readMixed.string.hasSuffix("\r\n\r\none\r\ntwo\r\nthree\r\n\r\nfive\r\n"))

    // An empty text in a multipart.
    let withAttachment = T.message(
      text: "",
      attachments: [
        OutgoingAttachment(
          source: .data(Data("z".utf8)), fileName: "z.txt", mediaType: "text/plain")
      ])
    T.expectRoundTrip(withAttachment, try T.write(withAttachment), text: "")
  }

  @Test func longLinesAreFlowedAndReadBackWhole() throws {
    let paragraph = String(
      repeating: "The quick brown fox jumps over the lazy dog, again and again. ", count: 10
    )
    .trimmingCharacters(in: .whitespaces)
    let text = """
      \(paragraph)
      > \(paragraph)
      >> \(paragraph)
      >>> \(paragraph)
      >>>> short
      >
      >>
      back to depth zero with  two  spaces  and   \(paragraph)
      -- \(paragraph)

      """
    let message = T.message(text: text)
    for encoding in [MessageWriter.TextEncoding.eightBit, .quotedPrintable] {
      let read = try T.write(message, options: .init(textEncoding: encoding))
      T.expectRoundTrip(
        message, read, text: text.replacingOccurrences(of: ">\n>>\n", with: "> \n>> \n"))
      let body = read.string.components(separatedBy: "\r\n\r\n").dropFirst().joined(
        separator: "\r\n\r\n")
      let lines = body.components(separatedBy: "\r\n")
      for line in lines { #expect(line.count <= 78, "\(line)") }
      #expect(lines.contains { $0.hasPrefix(">> ") && $0.hasSuffix(" ") })
      #expect(lines.contains(">"))
      #expect(lines.contains(">>"))
    }
  }

  @Test func wordsLongerThanALine() throws {
    let longWord = String(repeating: "x", count: 1_500)
    let longUTF8 = String(repeating: "й", count: 600)  // 1,200 bytes
    let text = "start \(longWord) end\n\(longUTF8)\nshort \(String(repeating: "y", count: 120)) z\n"
    for encoding in [MessageWriter.TextEncoding.eightBit, .quotedPrintable] {
      let message = T.message(text: text)
      let read = try T.write(message, options: .init(textEncoding: encoding))
      T.expectRoundTrip(message, read)
      // A line over 998 bytes cannot go in 7bit or 8bit.
      #expect(read.result.textTransferEncoding == .quotedPrintable)
      for line in read.string.components(separatedBy: "\r\n") { #expect(line.count <= 78) }
    }
    // A word of 120 characters needs no quoted-printable.
    let shortWord = T.message(text: "short \(String(repeating: "y", count: 120)) z\n")
    let read = try T.write(shortWord, options: .init(textEncoding: .eightBit))
    T.expectRoundTrip(shortWord, read)
    #expect(read.result.textTransferEncoding == .sevenBit)
  }

  @Test func eachTransferEncoding() throws {
    let ascii = T.message(text: "Plain ASCII.\n")
    #expect(
      try T.write(ascii, options: .init(textEncoding: .eightBit)).result
        .textTransferEncoding == .sevenBit)
    #expect(try T.write(ascii).result.textTransferEncoding == .sevenBit)

    let utf8 = T.message(text: "Привет! Ça va? 日本 🙂\n")
    let eight = try T.write(utf8, options: .init(textEncoding: .eightBit))
    T.expectRoundTrip(utf8, eight)
    #expect(eight.result.textTransferEncoding == .eightBit)
    #expect(eight.result.contains8BitBytes)
    #expect(!eight.result.needsSMTPUTF8)
    #expect(eight.string.contains("Content-Transfer-Encoding: 8bit\r\n"))
    #expect(eight.string.contains("Привет! Ça va? 日本 🙂\r\n"))

    let quoted = try T.write(utf8, options: .init(textEncoding: .quotedPrintable))
    T.expectRoundTrip(utf8, quoted)
    #expect(quoted.result.textTransferEncoding == .quotedPrintable)
    #expect(!quoted.result.contains8BitBytes)
    #expect(quoted.string.contains("Content-Transfer-Encoding: quoted-printable\r\n"))

    // A NUL cannot go in 7bit or 8bit.
    let nul = T.message(text: "a\u{0}b\n")
    let readNul = try T.write(nul, options: .init(textEncoding: .eightBit))
    T.expectRoundTrip(nul, readNul)
    #expect(readNul.result.textTransferEncoding == .quotedPrintable)
    #expect(readNul.string.contains("a=00b\r\n"))

    // In a multipart, 8bit text makes the multipart 8bit too.
    let mixed = T.message(
      text: "Grüße\n",
      attachments: [
        OutgoingAttachment(
          source: .data(Data([0])), fileName: "a.bin", mediaType: "application/octet-stream")
      ])
    let readMixed = try T.write(mixed, options: .init(textEncoding: .eightBit))
    T.expectRoundTrip(mixed, readMixed)
    #expect(
      readMixed.fieldLines("Content-Transfer-Encoding") == ["Content-Transfer-Encoding: 8bit"])
  }

  @Test func longReferencesAreFolded() throws {
    let ids = (0..<40).map {
      "<thread-\($0)-\(String(repeating: "q", count: $0 % 13))@mail.example.net>"
    }
    let message = T.message(
      subject: "Re: Re: thread", inReplyTo: [ids.last!],
      references: ids.map {
        $0.count % 2 == 0 ? $0 : String($0.dropFirst().dropLast())
      })
    let read = try T.write(message)
    T.expectRoundTrip(message, read)
    let lines = read.fieldLines("References")
    #expect(lines.count > 10)
    for line in lines { #expect(line.utf8.count <= 78, "\(line)") }
    let field = try #require(read.parsed.headerFields(named: "References").first)
    #expect(field.text.split(separator: " ").map(String.init) == ids)
    #expect(read.parsed.header("In-Reply-To") == ids.last)
  }

  @Test func bccIsWrittenOnlyWhenAsked() throws {
    let bcc = [
      EmailAddress(name: "Hidden Person", address: "hidden@example.com"),
      EmailAddress(address: "secret@example.org"),
    ]
    let message = T.message(bcc: bcc)
    let sent = try T.write(message)
    T.expectRoundTrip(message, sent)
    #expect(sent.parsed.headerFields(named: "Bcc").isEmpty)
    #expect(!sent.string.contains("hidden@example.com"))

    let filed = try T.write(message, options: .init(includesBcc: true))
    T.expectRoundTrip(message, filed)
    let field = try #require(filed.parsed.headerFields(named: "Bcc").first)
    #expect(AddressList.parse(field.rawValue, additional: nil) == bcc)
    // The same Message-ID when it is given back for the copy.
    let copy = try T.write(
      T.message(bcc: bcc, messageID: sent.result.messageID), options: .init(includesBcc: true))
    #expect(copy.result.messageID == sent.result.messageID)
  }

  @Test func headerInjectionIsRefused() throws {
    let attempts: [(OutgoingMessage, String)] = [
      (T.message(subject: "Hi\r\nBcc: victim@example.com"), "Subject"),
      (T.message(subject: "Hi\nX-Evil: 1"), "Subject"),
      (T.message(subject: "Hi\rX-Evil: 1"), "Subject"),
      (T.message(from: EmailAddress(name: "A\r\nBcc: x@y.z", address: "a@example.com")), "From"),
      (T.message(to: [EmailAddress(address: "b@example.com\r\nBcc: x@y.z")]), "To"),
      (T.message(cc: [EmailAddress(name: "C\n", address: "c@example.com")]), "Cc"),
      (T.message(bcc: [EmailAddress(address: "d@example.com\n")]), "Bcc"),
      (T.message(messageID: "id@example.com>\r\nX-Evil: 1"), "Message-ID"),
      (T.message(inReplyTo: ["<a@b>\r\nX-Evil: 1"]), "In-Reply-To"),
      (T.message(references: ["<a@b>", "c@d\n"]), "References"),
      (
        T.message(attachments: [
          OutgoingAttachment(
            source: .data(Data()), fileName: "a\r\nX-Evil: 1", mediaType: "text/plain")
        ]), "Content-Disposition"
      ),
      (
        T.message(attachments: [
          OutgoingAttachment(source: .data(Data()), fileName: "a", mediaType: "text/plain\r\nX: 1")
        ]), "Content-Type"
      ),
    ]
    for (message, field) in attempts {
      var sink = DataMessageSink()
      var random = SeededGenerator(seed: 1)
      #expect(throws: MessageWriterError.lineBreakInHeader(field: field)) {
        try MessageWriter().write(message, to: &sink, random: &random)
      }
      #expect(sink.data.isEmpty, "nothing written for \(field)")
    }
  }

  @Test func addressesThatAreNotAddrSpecsAreRefused() throws {
    let invalid = [
      "", "plainaddress", "@example.com", "a@", "a b@example.com", "a..b@example.com",
      ".a@example.com", "a.@example.com", "<a@example.com>", "a@b@example.com", "a@example..com",
      "a@exa mple.com", "\"unclosed@example.com", "a@[1.2.3.4", "a(b)@example.com",
      "a@example.com,b@example.com", "a\u{0}@example.com", "a@\u{85}example.com",
    ]
    for address in invalid {
      var sink = DataMessageSink()
      var random = SeededGenerator(seed: 1)
      #expect(throws: MessageWriterError.invalidAddress(field: "To", address: address)) {
        try MessageWriter().write(
          T.message(to: [EmailAddress(address: address)]), to: &sink, random: &random)
      }
    }
    let valid = [
      "a@example.com", "first.last+tag@sub.example.co.uk", "!#$%&'*+-/=?^_`{|}~@example.com",
      "\"quoted@local\"@example.com", "a@[192.0.2.1]", "a@localhost",
    ]
    for address in valid {
      #expect(throws: Never.self) { try T.write(T.message(to: [EmailAddress(address: address)])) }
    }
  }

  @Test func nonASCIIAddressesNeedSMTPUTF8() throws {
    let message = T.message(
      from: EmailAddress(name: "Пользователь", address: "пользователь@пример.рф"),
      to: [EmailAddress(address: "用户@例子.广告"), EmailAddress(address: "ascii@example.com")])
    let read = try T.write(message)
    T.expectRoundTrip(message, read)
    #expect(read.result.needsSMTPUTF8)
    #expect(read.result.contains8BitBytes)
    // Written as it is, not altered, and named after the From domain.
    #expect(read.string.contains("To: 用户@例子.广告, ascii@example.com\r\n"))
    #expect(read.result.messageID.hasSuffix("@пример.рф>"))

    // A Bcc recipient goes in the envelope even when the field is not written.
    let bccOnly = T.message(bcc: [EmailAddress(address: "josé@example.com")])
    let readBcc = try T.write(bccOnly)
    #expect(readBcc.result.needsSMTPUTF8)
    #expect(!readBcc.result.contains8BitBytes)
  }

  @Test func messageIDIsRandomOrGiven() throws {
    let first = try T.write(T.message(), seed: 42)
    let again = try T.write(T.message(), seed: 42)
    let other = try T.write(T.message(), seed: 43)
    #expect(first.result.messageID == again.result.messageID)
    #expect(first.result.messageID != other.result.messageID)
    #expect(first.data == again.data)
    let id = first.result.messageID
    #expect(id.hasPrefix("<") && id.hasSuffix("@example.com>"))
    let random = id.dropFirst().prefix { $0 != "@" }
    #expect(random.count == 32 && random.allSatisfy(\.isHexDigit))
    #expect(first.parsed.messageID == id)

    for given in ["abc.def@example.com", "<abc.def@example.com>", "x@[192.0.2.1]"] {
      let read = try T.write(T.message(messageID: given))
      #expect(read.parsed.messageID == "<" + given.trimmingCharacters(in: ["<", ">"]) + ">")
    }
    for bad in ["no-at-sign", "a b@example.com", "<a@b", "a@b c", "@example.com", "a@"] {
      var sink = DataMessageSink()
      var random = SeededGenerator(seed: 1)
      #expect(throws: MessageWriterError.invalidMessageID(field: "Message-ID", id: bad)) {
        try MessageWriter().write(T.message(messageID: bad), to: &sink, random: &random)
      }
    }
  }

  @Test func dateIsWrittenInUTCByDefault() throws {
    let date = try #require(MessageDate.parse("Fri, 21 Nov 1997 09:55:06 -0600"))
    var message = T.message()
    message.date = date.addingTimeInterval(0.75)
    let read = try T.write(message)
    #expect(read.fieldLines("Date") == ["Date: Fri, 21 Nov 1997 15:55:06 +0000"])
    T.expectRoundTrip(message, read)
    // The zone is a parameter: RFC 5322's own example.
    let zoned = try T.write(message, options: .init(zoneOffsetMinutes: -360))
    #expect(zoned.fieldLines("Date") == ["Date: Fri, 21 Nov 1997 09:55:06 -0600"])
    #expect(zoned.parsed.date == date)
    let east = try T.write(message, options: .init(zoneOffsetMinutes: 5 * 60 + 30))
    #expect(east.fieldLines("Date") == ["Date: Fri, 21 Nov 1997 21:25:06 +0530"])
    #expect(
      try DateText.text(Date(timeIntervalSince1970: 0), zoneMinutes: 0)
        == "Thu, 01 Jan 1970 00:00:00 +0000")
    #expect(
      try DateText.text(Date(timeIntervalSince1970: -1), zoneMinutes: 0)
        == "Wed, 31 Dec 1969 23:59:59 +0000")
    #expect(
      try DateText.text(Date(timeIntervalSince1970: 951_782_400), zoneMinutes: 0)
        == "Tue, 29 Feb 2000 00:00:00 +0000")
    #expect(throws: MessageWriterError.invalidZoneOffset(minutes: 24 * 60)) {
      try DateText.text(date, zoneMinutes: 24 * 60)
    }
    #expect(throws: MessageWriterError.dateOutOfRange) {
      try DateText.text(Date(timeIntervalSince1970: 1e13), zoneMinutes: 0)
    }
    #expect(throws: MessageWriterError.dateOutOfRange) {
      try DateText.text(Date.distantFuture.addingTimeInterval(1e12), zoneMinutes: 0)
    }
  }

  @Test func mediaTypesAreCheckedAndLookedUp() throws {
    #expect(MediaTypes.type(forFileName: "Report.PDF") == "application/pdf")
    #expect(MediaTypes.type(forFileName: "archive.tar.gz") == "application/gzip")
    #expect(MediaTypes.type(forFileName: "README") == "application/octet-stream")
    #expect(MediaTypes.type(forFileName: ".hidden") == "application/octet-stream")
    #expect(MediaTypes.type(forFileName: "mail.eml") == "application/octet-stream")
    #expect(MediaTypes.type(forExtension: "jpeg") == "image/jpeg")
    for bad in ["pdf", "application/", "/pdf", "application/pdf; x=1", "a/b/c", "text /plain"] {
      #expect(throws: MessageWriterError.invalidMediaType(bad)) {
        try MediaParameters.checkedMediaType(bad)
      }
    }
    for refused in ["multipart/mixed", "message/rfc822", "Message/Partial"] {
      #expect(throws: MessageWriterError.unsupportedAttachmentType(refused.lowercased())) {
        try MediaParameters.checkedMediaType(refused)
      }
    }
  }

  @Test func writingAFile() throws {
    let directory = try T.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("outgoing.eml")
    let message = T.message(text: "To a file.\n")
    let result = try MessageWriter().write(message, toFile: url)
    let data = try Data(contentsOf: url)
    T.checkWellFormed(data, result)
    #expect(MessageParser().parse(data).plainText == "To a file.\n")
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)

    // An existing file is never overwritten.
    #expect(throws: MessageWriterError.fileNotWritten(code: EEXIST)) {
      try MessageWriter().write(message, toFile: url)
    }
    #expect(try Data(contentsOf: url) == data)

    // A failure while writing removes the file.
    let failing = directory.appendingPathComponent("failing.eml")
    let missing = T.message(attachments: [
      OutgoingAttachment(file: directory.appendingPathComponent("missing.pdf"))
    ])
    #expect(throws: MessageWriterError.attachmentUnreadable(index: 0, code: ENOENT)) {
      try MessageWriter().write(missing, toFile: failing)
    }
    #expect(!FileManager.default.fileExists(atPath: failing.path))
    let notAFile = T.message(attachments: [
      OutgoingAttachment(source: .data(Data()), fileName: "ok", mediaType: "text/plain"),
      OutgoingAttachment(file: directory),
    ])
    #expect(throws: MessageWriterError.attachmentNotAFile(index: 1)) {
      try MessageWriter().write(notAFile, toFile: failing)
    }
    #expect(!FileManager.default.fileExists(atPath: failing.path))
    // Input errors are found before the file is created.
    #expect(throws: MessageWriterError.lineBreakInHeader(field: "Subject")) {
      try MessageWriter().write(T.message(subject: "a\nb"), toFile: failing)
    }
    #expect(!FileManager.default.fileExists(atPath: failing.path))
  }

  /// A failure that only closing reports (a deferred write) removes the file, and the file is
  /// closed once.
  @Test func aFailingCloseRemovesTheFile() throws {
    let directory = try T.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("closing.eml")
    final class Closes {
      var descriptors: [Int32] = []
    }
    let closes = Closes()
    var random = SeededGenerator(seed: 3)
    #expect(throws: MessageWriterError.fileNotWritten(code: EIO)) {
      try MessageWriter().write(T.message(), toFile: url, random: &random) { descriptor in
        closes.descriptors.append(descriptor)
        _ = close(descriptor)
        errno = EIO
        return -1
      }
    }
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(closes.descriptors.count == 1)
  }

  @Test func boundaryNeverOccursInTheText() throws {
    // A generator whose first boundary the text holds: the writer draws another.
    var probe = SeededGenerator(seed: 9)
    _ = PreparedMessage.newMessageID(domain: "example.com", random: &probe)
    let trap = String(
      decoding: PreparedMessage.newBoundary(notIn: [], random: &probe), as: UTF8.self)
    let message = T.message(
      text: "--\(trap)\n--\(trap)--\n",
      attachments: [
        OutgoingAttachment(
          source: .data(Data("a".utf8)), fileName: "a.txt", mediaType: "text/plain")
      ])
    let read = try T.write(message, seed: 9)
    #expect(!read.string.contains("boundary=\"\(trap)\""))
    T.expectRoundTrip(message, read)
    #expect(PreparedMessage.containsDelimiter(Array("x\r\n--ab\r\n".utf8), Array("ab".utf8)))
    #expect(!PreparedMessage.containsDelimiter(Array("x --ab\r\n".utf8), Array("ab".utf8)))
  }

  @Test func randomTextsRoundTrip() throws {
    let pieces = [
      " ", "  ", "word", "From ", ">", "> ", "-- ", ".", "é", "日本", "🙂", "\n", "\r\n", "\r",
      "\t", String(repeating: "long", count: 30), "=", "=?", "?=", "--", "\u{0}",
    ]
    var generator = SeededGenerator(seed: 0xF10E)
    for round in 0..<300 {
      var text = ""
      for _ in 0..<Int.random(in: 0...60, using: &generator) {
        text += pieces.randomElement(using: &generator)!
      }
      let encoding: MessageWriter.TextEncoding = round % 2 == 0 ? .eightBit : .quotedPrintable
      let read = try T.write(T.message(text: text), options: .init(textEncoding: encoding))
      #expect(
        read.parsed.plainText == Self.expectedText(text), "round \(round): \(text.debugDescription)"
      )
    }
  }

  /// A difference between writer and reader: a quoted local part is written as given, but the
  /// reader drops its quotes (keeping the white space inside them), so `"john doe"@example.com`
  /// reads back as `john doe@example.com` (``MessageResponses/writable(_:)`` quotes it again).
  @Test func quotedLocalPartReadsBackWithoutItsQuotes() throws {
    let message = T.message(
      to: [EmailAddress(name: "John", address: "\"john doe\"@example.com")])
    let read = try T.write(message)
    #expect(read.fieldLines("To") == ["To: John <\"john doe\"@example.com>"])
    #expect(read.parsed.to == [EmailAddress(name: "John", address: "john doe@example.com")])
  }

  /// What the parser gives for a text written: the writer's normalisation of quote marks and
  /// trailing spaces applied to `text`.
  static func expectedText(_ text: String) -> String {
    var lines: [String] = []
    for line in FlowedWriter.logicalLines(text) {
      var content = String(String.UnicodeScalarView(line))[...]
      var depth = 0
      while content.first == ">" {
        depth += 1
        content = content.dropFirst()
      }
      if depth > 0, content.first == " " { content = content.dropFirst() }
      if content != "-- " {
        while content.last == " " { content = content.dropLast() }
      }
      lines.append((depth > 0 ? String(repeating: ">", count: depth) + " " : "") + content)
    }
    return lines.map { $0 + "\n" }.joined()
  }
}
