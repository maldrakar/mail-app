import Foundation
import MailModel

/// Replies and forwards (0027): the ``OutgoingMessage`` that composing starts from, derived from
/// a message read by ``MessageParser``, so that the app and the command-line client start from
/// the same message.
///
/// - A reply goes to the original's Reply-To, else its From; a reply to all adds its To and
///   Cc. The replying account's own address is removed, and no address is listed twice
///   (``sameAddress(_:_:)``). A reply to a message the account sent goes to that message's
///   recipients. Bcc is never derived.
/// - The subject gains one "Re: " or "Fwd: ", unless it already starts with such a prefix
///   (``replySubject(_:)``, ``forwardSubject(_:)``).
/// - A reply's In-Reply-To and References follow RFC 5322 3.6.4; a forward has neither.
/// - A reply quotes the original's text one level deeper below an attribution line
///   (``attribution(sender:date:zoneOffsetMinutes:)``); a forward puts a header block of the
///   original above its text, unquoted, and attaches its attachments again.
///
/// The text the user writes goes above the quote or the forwarded message, after one empty line.
/// Dates in the text are written in English, in the zone given (UTC by default, so that the
/// text does not tell where the user is), the same on every platform.
public enum MessageResponses {
  /// A reply to `original` from `identity` (the account's address and display name), dated
  /// `date`, with `text` above the quote.
  ///
  /// - Parameters:
  ///   - all: Whether the reply goes to all of the original's recipients.
  ///   - zoneOffsetMinutes: The zone of the date in the attribution line, in minutes east of
  ///     UTC (-1439 to 1439; anything else is UTC).
  ///   - htmlText: The text of sanitised HTML, as the message is shown as text (`show`). Called
  ///     only for an original without a plain-text body, with its HTML sanitised by
  ///     ``HTMLSanitizer`` (remote images blocked).
  public static func reply(
    to original: ReadableMessage, all: Bool = false, from identity: EmailAddress, date: Date,
    text: String = "", zoneOffsetMinutes: Int = 0, htmlText: (String) -> String
  ) -> OutgoingMessage {
    let (to, cc) = replyRecipients(
      from: original.from, replyTo: replyTo(of: original), to: original.to, cc: original.cc,
      all: all, identity: identity)
    let thread = threadIDs(
      messageID: original.messageID, inReplyTo: messageIDs(original, "in-reply-to"),
      references: messageIDs(original, "references"))
    let quote =
      attribution(
        sender: original.from.first, date: original.date, zoneOffsetMinutes: zoneOffsetMinutes)
      + "\n" + quoted(originalText(original, htmlText: htmlText))
    return OutgoingMessage(
      from: identity, to: to, cc: cc, subject: replySubject(original.subject ?? ""), date: date,
      inReplyTo: thread.inReplyTo, references: thread.references,
      text: above(text, quote))
  }

  /// A forward as ``forward(_:from:date:text:zoneOffsetMinutes:htmlText:attachmentSource:)``,
  /// each attachment's decoded bytes held in memory.
  public static func forward(
    _ original: ReadableMessage, from identity: EmailAddress, date: Date, text: String = "",
    zoneOffsetMinutes: Int = 0, htmlText: (String) -> String
  ) -> OutgoingMessage {
    forward(
      original, from: identity, date: date, text: text, zoneOffsetMinutes: zoneOffsetMinutes,
      htmlText: htmlText, attachmentSource: { .data($0.decodedData()) })
  }

  /// A forward of `original` from `identity`, dated `date`, with `text` above the forwarded
  /// message: a header block (From, Date, Subject, To, Cc, each when the original has it), the
  /// original's text as it was (its quotes at their depth), and its attachments.
  ///
  /// Every part of ``ReadableMessage/attachments`` is attached again, in order, named by
  /// ``AttachmentFileName/safe(_:index:mediaType:)`` (from 1). An attached message keeps its
  /// own attachments inside it: it goes as `application/octet-stream` with a name ending in
  /// `.eml` (RFC 2046 does not allow `message/rfc822` in Base64). Images that the HTML showed
  /// in place are attached too, since the text cannot show them.
  ///
  /// - Parameters:
  ///   - zoneOffsetMinutes: The zone of the date in the header block, as for
  ///     ``reply(to:all:from:date:text:zoneOffsetMinutes:htmlText:)``.
  ///   - htmlText: As for ``reply(to:all:from:date:text:zoneOffsetMinutes:htmlText:)``.
  ///   - attachmentSource: Where each part's bytes come from: the caller can copy a part to a
  ///     file and give the file, so that its bytes are never all in memory.
  public static func forward(
    _ original: ReadableMessage, from identity: EmailAddress, date: Date, text: String = "",
    zoneOffsetMinutes: Int = 0, htmlText: (String) -> String,
    attachmentSource: (MessagePart) throws -> OutgoingAttachment.Source
  ) rethrows -> OutgoingMessage {
    var block = [forwardHeading]
    func row(_ label: String, _ value: String) {
      if !value.isEmpty { block.append(label + ": " + value) }
    }
    row("From", original.from.map(displayed).joined(separator: ", "))
    row(
      "Date",
      original.date.map { dateText($0, zoneOffsetMinutes: zoneOffsetMinutes) } ?? "")
    row("Subject", original.subject ?? "")
    row("To", original.to.map(displayed).joined(separator: ", "))
    row("Cc", original.cc.map(displayed).joined(separator: ", "))
    let body = quoted(originalText(original, htmlText: htmlText), levels: 0)
    let forwarded = block.joined(separator: "\n") + "\n" + (body.isEmpty ? "" : "\n" + body)
    var attachments: [OutgoingAttachment] = []
    for (index, part) in original.attachments.enumerated() {
      let (name, type) = forwardedName(part, index: index + 1)
      attachments.append(
        OutgoingAttachment(source: try attachmentSource(part), fileName: name, mediaType: type))
    }
    return OutgoingMessage(
      from: identity, subject: forwardSubject(original.subject ?? ""), date: date,
      text: above(text, forwarded), attachments: attachments)
  }

  /// The first line of a forward's header block.
  public static let forwardHeading = "---------- Forwarded message ----------"

  // MARK: - Recipients

  /// The To and Cc of a reply, as ``reply(to:all:from:date:text:zoneOffsetMinutes:htmlText:)``
  /// derives them.
  ///
  /// - A reply goes to `replyTo` when it is not empty, else to `from`; a reply to all adds `to`
  ///   to the To and keeps `cc` as the Cc.
  /// - A message from `identity` (every From address is the account's own) is answered as the
  ///   account's sent mail is: the reply goes to its To, a reply to all to its To and Cc.
  /// - The account's own address is removed, and an address listed before is not listed again
  ///   (the first one, with its name, stays). When that leaves no To, the Cc moves to the To;
  ///   when it leaves no recipient at all, the reply goes to the original's sender (the account
  ///   itself for a note it sent to itself).
  /// - An address whose local part needs quotes (the parser gives it without them) gets them
  ///   back (``writable(_:)``).
  public static func replyRecipients(
    from: [EmailAddress], replyTo: [EmailAddress], to: [EmailAddress], cc: [EmailAddress],
    all: Bool, identity: EmailAddress
  ) -> (to: [EmailAddress], cc: [EmailAddress]) {
    let own = !from.isEmpty && from.allSatisfy { sameAddress($0, identity) }
    let primary = own ? to : (replyTo.isEmpty ? from : replyTo)
    var seen: [String] = [addressKey(identity.address)]
    func kept(_ list: [EmailAddress]) -> [EmailAddress] {
      var result: [EmailAddress] = []
      for address in list {
        let key = addressKey(address.address)
        guard !seen.contains(key) else { continue }
        seen.append(key)
        result.append(writable(address))
      }
      return result
    }
    var newTo = kept(primary + (all && !own ? to : []))
    var newCc = all ? kept(cc) : []
    if newTo.isEmpty {
      newTo = newCc
      newCc = []
    }
    if newTo.isEmpty {
      // Nobody else: the sender, as the original names it.
      let fallback = replyTo.isEmpty || own ? from : replyTo
      newTo = fallback.prefix(1).map(writable)
    }
    return (newTo, newCc)
  }

  /// Whether two addresses are the same mailbox: compared without regard to case (in the
  /// domain, as DNS does, and in the local part, as the providers this client serves do), and
  /// with a quoted local part the same as the text inside its quotes.
  public static func sameAddress(_ first: EmailAddress, _ second: EmailAddress) -> Bool {
    addressKey(first.address) == addressKey(second.address)
  }

  /// The address with its local part in quotes when it needs them to be an addr-spec: the
  /// parser removes the quotes of `"john,doe"@example.com`, and the writer refuses
  /// `john,doe@example.com`. An address that is an addr-spec, or that quotes cannot make one,
  /// is returned as it is (the writer reports the latter).
  public static func writable(_ address: EmailAddress) -> EmailAddress {
    let text = address.address
    guard AddressSyntax.domain(ofAddrSpec: text) == nil,
      let at = text.lastIndex(of: "@"), at != text.startIndex
    else { return address }
    let local = text[..<at]
    let domain = text[text.index(after: at)...]
    guard AddressSyntax.domain(ofAddrSpec: "x@" + domain) != nil,
      local.unicodeScalars.allSatisfy({
        $0 == " " || $0 == "\t" || AddressSyntax.isVisible($0)
      })
    else { return address }
    var quotedLocal = "\""
    for character in local {
      if character == "\"" || character == "\\" { quotedLocal.append("\\") }
      quotedLocal.append(character)
    }
    quotedLocal += "\"@" + domain
    return EmailAddress(name: address.name, address: quotedLocal)
  }

  /// An address for comparing: lower case, a quoted local part without its quotes.
  static func addressKey(_ address: String) -> String {
    let text = address.trimmingASCIIWhitespace()
    guard let at = text.lastIndex(of: "@") else { return text.lowercased() }
    var local = String(text[..<at])
    if local.count >= 2, local.hasPrefix("\""), local.hasSuffix("\"") {
      var unquoted = ""
      var escaped = false
      for character in local.dropFirst().dropLast() {
        if !escaped, character == "\\" {
          escaped = true
          continue
        }
        escaped = false
        unquoted.append(character)
      }
      local = unquoted
    }
    return (local + text[at...]).lowercased()
  }

  /// The Reply-To addresses of a message.
  static func replyTo(of message: ReadableMessage) -> [EmailAddress] {
    guard let field = message.headerFields(named: "reply-to").first else { return [] }
    return AddressList.parse(field.rawValue, additional: nil)
  }

  // MARK: - Subjects

  /// The subject of a reply: `subject` with "Re: " before it, unless it already starts with a
  /// reply prefix (``hasPrefix(_:in:)`` with ``replyPrefixes``).
  public static func replySubject(_ subject: String) -> String {
    let trimmed = subject.trimmingASCIIWhitespace()
    return hasPrefix(trimmed, in: replyPrefixes) ? trimmed : "Re: " + trimmed
  }

  /// The subject of a forward: `subject` with "Fwd: " before it, unless it already starts with
  /// a forward prefix (``hasPrefix(_:in:)`` with ``forwardPrefixes``).
  public static func forwardSubject(_ subject: String) -> String {
    let trimmed = subject.trimmingASCIIWhitespace()
    return hasPrefix(trimmed, in: forwardPrefixes) ? trimmed : "Fwd: " + trimmed
  }

  /// The words that mark a reply, in lower case: English, and those of widely used clients in
  /// other languages (German, Scandinavian, Dutch, Polish, Italian, Turkish, Russian, Chinese).
  public static let replyPrefixes: Set<String> = [
    "re", "aw", "sv", "antw", "odp", "rif", "ynt", "отв", "回复", "答复",
  ]

  /// The words that mark a forward, in lower case: English, and those of widely used clients
  /// in other languages (German, French, Spanish, Dutch, Portuguese, Russian, Chinese).
  public static let forwardPrefixes: Set<String> = [
    "fwd", "fw", "wg", "tr", "rv", "doorst", "enc", "пересл", "转发",
  ]

  /// Whether `subject` starts with one of `words` (in any case) as a prefix: the word, an
  /// optional counter (`[2]`, `(2)` or `^2`), optional spaces, and a colon (`:` or the
  /// full-width `：`). Bracketed tags before it, such as a mailing list's `[list]`, are skipped.
  public static func hasPrefix(_ subject: String, in words: Set<String>) -> Bool {
    var rest = Substring(subject)
    func skipSpaces() { rest = rest.drop { $0 == " " || $0 == "\t" } }
    skipSpaces()
    while rest.first == "[", let close = rest.firstIndex(of: "]") {
      rest = rest[rest.index(after: close)...]
      skipSpaces()
    }
    let word = rest.prefix { $0.isLetter }
    guard !word.isEmpty, words.contains(word.lowercased()) else { return false }
    rest = rest.dropFirst(word.count)
    if let open = rest.first, open == "[" || open == "(" || open == "^" {
      let digits = rest.dropFirst().prefix { $0.isASCII && $0.isNumber }
      guard !digits.isEmpty else { return false }
      rest = rest.dropFirst(1 + digits.count)
      if open != "^" {
        guard rest.first == (open == "[" ? "]" : ")") else { return false }
        rest = rest.dropFirst()
      }
    }
    skipSpaces()
    return rest.first == ":" || rest.first == "："
  }

  // MARK: - Thread

  /// The In-Reply-To and References of a reply to a message with these fields (RFC 5322
  /// 3.6.4), as bare message ids (`left@right`, without angle brackets).
  ///
  /// In-Reply-To is the parent's Message-ID, and none without one. References is the parent's
  /// References followed by its Message-ID; without References, its In-Reply-To when that
  /// holds a single id, followed by its Message-ID; nothing when it has none of the three. All
  /// of a long References field is kept (the writer folds it). An id that the writer could not
  /// write (with white space or angle brackets inside, or too long for a header line) is left
  /// out: a reply is never held up by a malformed id of another message.
  public static func threadIDs(messageID: String?, inReplyTo: [String], references: [String])
    -> (inReplyTo: [String], references: [String])
  {
    let parent = messageID.flatMap { messageIDs(in: $0).first ?? usable($0) }
    let earlier = references.isEmpty ? (inReplyTo.count == 1 ? inReplyTo : []) : references
    let thread = earlier.compactMap(usable) + (parent.map { [$0] } ?? [])
    return (parent.map { [$0] } ?? [], thread)
  }

  /// The longest message id kept, in UTF-8 bytes: with its angle brackets and a field name, it
  /// fits a header line of 998 bytes.
  static let maximumIDBytes = 900

  /// `id` without angle brackets when the writer can write it, else `nil`.
  private static func usable(_ id: String) -> String? {
    var bare = id.trimmingASCIIWhitespace()
    if bare.hasPrefix("<"), bare.hasSuffix(">"), bare.count >= 2 {
      bare = String(bare.dropFirst().dropLast())
    }
    guard !bare.isEmpty, bare.utf8.count <= maximumIDBytes,
      (try? AddressSyntax.reference(bare, field: "References")) != nil
    else { return nil }
    return bare
  }

  /// The message ids of the first field named `name`.
  private static func messageIDs(_ message: ReadableMessage, _ name: String) -> [String] {
    guard let field = message.headerFields(named: name).first else { return [] }
    return messageIDs(in: HeaderText.plainText(HeaderText.unfold(field.rawValue)))
  }

  /// The `<...>` message ids in `text`, without their brackets and white space.
  static func messageIDs(in text: String) -> [String] {
    var ids: [String] = []
    var current: String?
    for character in text {
      if character == "<" {
        current = ""
      } else if character == ">", let id = current {
        if !id.isEmpty { ids.append(id) }
        current = nil
      } else if !character.isWhitespace {
        current?.append(character)
      }
    }
    return ids
  }

  // MARK: - Text

  /// The attribution line above a quote: `On <date>, <sender> wrote:`, the sender by name,
  /// else by address; without the date when it is unknown.
  public static func attribution(sender: EmailAddress?, date: Date?, zoneOffsetMinutes: Int)
    -> String
  {
    let name = sender.map { address -> String in
      let name = address.name?.trimmingASCIIWhitespace() ?? ""
      return name.isEmpty ? address.address : name
    }
    let who = name.flatMap { $0.isEmpty ? nil : $0 }
    guard let date else { return (who ?? "The sender") + " wrote:" }
    return "On " + dateText(date, zoneOffsetMinutes: zoneOffsetMinutes) + ", "
      + (who ?? "the sender") + " wrote:"
  }

  /// `Sat, 5 Dec 2026 at 14:03 UTC` (or `+0100` for another zone): English, the same on every
  /// platform.
  public static func dateText(_ date: Date, zoneOffsetMinutes: Int) -> String {
    let zone = (-1439...1439).contains(zoneOffsetMinutes) ? zoneOffsetMinutes : 0
    let seconds = Int(date.timeIntervalSince1970.rounded(.down)) + zone * 60
    let days = Int((Double(seconds) / 86_400).rounded(.down))
    let secondOfDay = seconds - days * 86_400
    let (year, month, day) = civil(fromDays: days)
    let weekdays = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"]
    let months = [
      "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]
    func twoDigits(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }
    let weekday = weekdays[((days % 7) + 7) % 7]
    let time = twoDigits(secondOfDay / 3_600) + ":" + twoDigits(secondOfDay % 3_600 / 60)
    let zoneText =
      zone == 0
      ? "UTC"
      : (zone < 0 ? "-" : "+") + twoDigits(abs(zone) / 60) + twoDigits(abs(zone) % 60)
    return "\(weekday), \(day) \(months[month - 1]) \(year) at \(time) \(zoneText)"
  }

  /// The year, month and day of a day counted from 1970-01-01 (Howard Hinnant's algorithm,
  /// the inverse of ``MessageDate/daysFromCivil(year:month:day:)``).
  static func civil(fromDays days: Int) -> (year: Int, month: Int, day: Int) {
    let shifted = days + 719_468
    let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
    let dayOfEra = shifted - era * 146_097
    let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
    let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
    let monthIndex = (5 * dayOfYear + 2) / 153
    let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
    let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
    return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
  }

  /// `text` with each line `levels` quote levels deeper, in the writer's model: a quoted line
  /// is a run of `>`, one per level, and a space before its text (`>> text`, not `> > text`;
  /// an empty quoted line is the marks alone).
  ///
  /// A line's depth is read as mail written without format=flowed writes it: its leading `>`,
  /// with single spaces between them (`> > text` is two levels), and one space after them. So a
  /// line that starts with `>` is always read as a quote, as the writer writes it. Line breaks
  /// may be LF, CRLF or CR; blank lines and white space at the end of the text are removed.
  public static func quoted(_ text: String, levels: Int = 1) -> String {
    var lines: [String] = []
    for scalars in FlowedWriter.logicalLines(trailingSpaceRemoved(text)) {
      var content = scalars[...]
      var depth = 0
      while content.first == ">" {
        depth += 1
        content = content.dropFirst()
        if content.first == " ", content.dropFirst().first == ">" { content = content.dropFirst() }
      }
      if depth > 0, content.first == " " { content = content.dropFirst() }
      depth += max(0, levels)
      var line = depth > 0 ? String(repeating: ">", count: depth) : ""
      if depth > 0, !content.isEmpty { line += " " }
      line.unicodeScalars.append(contentsOf: content)
      lines.append(line)
    }
    return lines.joined(separator: "\n")
  }

  /// `text` without white space and line breaks at its end.
  private static func trailingSpaceRemoved(_ text: String) -> String {
    let scalars = text.unicodeScalars
    var end = scalars.endIndex
    while end > scalars.startIndex {
      let previous = scalars.index(before: end)
      guard [" ", "\t", "\n", "\r"].contains(scalars[previous]) else { break }
      end = previous
    }
    return String(scalars[..<end])
  }

  /// The original's text: its plain-text body, else the text of its sanitised HTML.
  private static func originalText(_ message: ReadableMessage, htmlText: (String) -> String)
    -> String
  {
    if let plain = message.plainText { return plain }
    guard let html = message.html else { return "" }
    return htmlText(HTMLSanitizer().sanitize(html, remoteImages: .blocked).html)
  }

  /// The user's `text` above `rest`, one empty line between them.
  private static func above(_ text: String, _ rest: String) -> String {
    trailingSpaceRemoved(text) + "\n\n" + rest
  }

  /// `Name <address>`, or the address alone.
  private static func displayed(_ address: EmailAddress) -> String {
    let name = address.name?.trimmingASCIIWhitespace() ?? ""
    return name.isEmpty ? address.address : name + " <" + address.address + ">"
  }

  // MARK: - Attachments

  /// The file name and media type a part is forwarded with.
  static func forwardedName(_ part: MessagePart, index: Int) -> (String, String) {
    var name = AttachmentFileName.safe(part.fileName, index: index, mediaType: part.mediaType)
    guard !part.isMessage else {
      if !name.lowercased().hasSuffix(".eml") { name += ".eml" }
      return (name, MediaTypes.fallback)
    }
    let type = (try? MediaParameters.checkedMediaType(part.mediaType)) ?? MediaTypes.fallback
    return (name, type)
  }
}
