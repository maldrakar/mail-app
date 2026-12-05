import MailEngine

/// What `show` writes of a message read through the engine (0021): its text, or its sanitised
/// HTML. The text is the sender's: it reaches a terminal only through
/// ``TextWidth/sanitizeLines(_:)``.
enum ReadableText {
  /// The message's text: its plain-text body, else the text of its sanitised HTML; `nil` when
  /// it has neither (only attachments, say).
  static func text(of message: OpenedMessage) -> String? {
    if let plain = message.content.plainText { return trimmed(plain) }
    if case .html(let html) = message.display { return HTMLText.text(from: html.html) }
    return nil
  }

  /// The message's sanitised HTML document; for a message without HTML, a document that holds
  /// its text (escaped), or an empty one.
  static func html(of message: OpenedMessage) -> String {
    switch message.display {
    case .html(let html): html.html
    case .plain(let text): HTMLText.document(text: text)
    case .empty: HTMLText.document(text: "")
    }
  }

  /// `text` without the blank lines and spaces at its end.
  static func trimmed(_ text: String) -> String {
    let scalars = text.unicodeScalars
    var end = scalars.endIndex
    while end > scalars.startIndex {
      let previous = scalars.index(before: end)
      guard [" ", "\n", "\t", "\r"].contains(scalars[previous]) else { break }
      end = previous
    }
    return String(scalars[..<end])
  }
}

/// The text of sanitised HTML, for a terminal: tags removed, entities decoded, white space
/// collapsed outside preformatted elements, a line break for each block, nothing of the head
/// or of style sheets. It reads only what ``MailContent/HTMLSanitizer`` writes (well nested, every
/// `<` in text escaped), in one pass, in time linear in its length. Links and images show only
/// their text.
enum HTMLText {
  private static let skipped: Set<String> = ["head", "style", "script", "title", "template"]
  private static let paragraphs: Set<String> = [
    "p", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "table", "ul", "ol", "dl", "pre", "hr",
  ]
  private static let blocks: Set<String> = [
    "div", "tr", "li", "dt", "dd", "section", "article", "header", "footer", "nav", "aside",
    "main", "center", "address", "figure", "figcaption", "caption", "details", "summary",
    "tbody", "thead", "tfoot", "body",
  ]
  private static let voidElements: Set<String> = [
    "br", "img", "hr", "wbr", "col", "area", "input", "meta", "link", "base", "source", "track",
    "embed", "param",
  ]

  private struct Open {
    var name: String
    var preformatted: Bool
  }

  private struct Writer {
    var output: [UInt8] = []
    var pendingSpace = false

    mutating func text(_ byte: UInt8, preformatted: Bool) {
      if preformatted {
        output.append(byte)
        pendingSpace = false
        return
      }
      if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C {
        pendingSpace = true
        return
      }
      if pendingSpace, let last = output.last, last != 0x0A, last != 0x20 { output.append(0x20) }
      pendingSpace = false
      output.append(byte)
    }

    mutating func scalar(_ scalar: Unicode.Scalar, preformatted: Bool) {
      for byte in String(Character(scalar)).utf8 { text(byte, preformatted: preformatted) }
    }

    mutating func lineBreak() {
      pendingSpace = false
      if let last = output.last, last != 0x0A { output.append(0x0A) }
    }

    mutating func paragraphBreak() {
      lineBreak()
      guard !output.isEmpty else { return }
      if output.count < 2 || output[output.count - 2] != 0x0A { output.append(0x0A) }
    }
  }

  /// The text of `html`.
  static func text(from html: String) -> String {
    let bytes = Array(html.utf8)
    var writer = Writer()
    var stack: [Open] = []
    var skipDepth = 0
    var preformattedDepth = 0
    var index = 0
    while index < bytes.count {
      let byte = bytes[index]
      if byte == UInt8(ascii: "<"), let tag = Tag.read(bytes, at: index) {
        index = tag.end
        guard let name = tag.name else { continue }
        if tag.closing {
          guard let position = stack.lastIndex(where: { $0.name == name }) else { continue }
          for open in stack[position...].reversed() {
            if skipped.contains(open.name) { skipDepth -= 1 }
            if open.preformatted { preformattedDepth -= 1 }
          }
          stack.removeSubrange(position...)
          if skipDepth == 0 { close(name, &writer) }
          continue
        }
        if skipDepth == 0 { open(name, &writer) }
        guard !tag.selfClosing, !voidElements.contains(name) else { continue }
        let preformatted =
          name == "pre" || name == "textarea" || tag.attributes.contains("white-space:pre")
        stack.append(Open(name: name, preformatted: preformatted))
        if skipped.contains(name) { skipDepth += 1 }
        if preformatted { preformattedDepth += 1 }
        continue
      }
      index += 1
      guard skipDepth == 0 else { continue }
      let preformatted = preformattedDepth > 0
      if byte == UInt8(ascii: "&"), let (scalar, end) = entity(bytes, at: index - 1) {
        index = end
        if scalar == "\u{A0}" {
          writer.pendingSpace = false
          writer.output.append(0x20)
        } else {
          writer.scalar(scalar, preformatted: preformatted)
        }
        continue
      }
      writer.text(byte, preformatted: preformatted)
    }
    return tidy(String(decoding: writer.output, as: UTF8.self))
  }

  private static func open(_ name: String, _ writer: inout Writer) {
    if name == "br" {
      writer.pendingSpace = false
      writer.output.append(0x0A)
    } else if paragraphs.contains(name) {
      writer.paragraphBreak()
    } else if name == "li" {
      writer.lineBreak()
      writer.output += Array("- ".utf8)
    } else if blocks.contains(name) {
      writer.lineBreak()
    } else if name == "td" || name == "th" {
      if let last = writer.output.last, last != 0x0A { writer.pendingSpace = true }
    }
  }

  private static func close(_ name: String, _ writer: inout Writer) {
    if paragraphs.contains(name) {
      writer.paragraphBreak()
    } else if blocks.contains(name) || name == "li" {
      writer.lineBreak()
    }
  }

  /// Lines without trailing spaces; at most one blank line in a row; none at the start or end.
  private static func tidy(_ text: String) -> String {
    var lines: [Substring] = []
    var blank = true
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      var line = line
      while line.last == " " { line.removeLast() }
      if line.isEmpty {
        if !blank { lines.append(line) }
        blank = true
      } else {
        lines.append(line)
        blank = false
      }
    }
    while lines.last?.isEmpty == true { lines.removeLast() }
    return lines.joined(separator: "\n")
  }

  /// A tag at `start` (a `<`): its lower-case name (`nil` for a comment or a declaration), its
  /// attributes' text in lower case without spaces, and where it ends.
  private struct Tag {
    var name: String?
    var closing: Bool
    var selfClosing: Bool
    var attributes: String
    var end: Int

    static func read(_ bytes: [UInt8], at start: Int) -> Tag? {
      var index = start + 1
      guard index < bytes.count else { return nil }
      if bytes[index] == UInt8(ascii: "!") || bytes[index] == UInt8(ascii: "?") {
        let isComment =
          index + 2 < bytes.count && bytes[index + 1] == UInt8(ascii: "-")
          && bytes[index + 2] == UInt8(ascii: "-")
        let end = isComment ? endOfComment(bytes, from: index + 3) : endOfTag(bytes, from: index)
        return Tag(name: nil, closing: false, selfClosing: true, attributes: "", end: end)
      }
      let closing = bytes[index] == UInt8(ascii: "/")
      if closing { index += 1 }
      let nameStart = index
      while index < bytes.count, isNameByte(bytes[index]) { index += 1 }
      guard index > nameStart else { return nil }
      let name = String(decoding: bytes[nameStart..<index], as: UTF8.self).lowercased()
      var attributes: [UInt8] = []
      var quote: UInt8?
      while index < bytes.count {
        let byte = bytes[index]
        index += 1
        if let open = quote {
          if byte == open { quote = nil }
        } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
          quote = byte
        } else if byte == UInt8(ascii: ">") {
          break
        }
        if byte != 0x20 { attributes.append(byte) }
      }
      let selfClosing =
        attributes.count >= 2 && attributes[attributes.count - 2] == UInt8(ascii: "/")
      return Tag(
        name: name, closing: closing, selfClosing: selfClosing,
        attributes: String(decoding: attributes, as: UTF8.self).lowercased(), end: index)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
      (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
        || byte == UInt8(ascii: "-")
    }

    private static func endOfTag(_ bytes: [UInt8], from start: Int) -> Int {
      var index = start
      while index < bytes.count, bytes[index] != UInt8(ascii: ">") { index += 1 }
      return min(index + 1, bytes.count)
    }

    private static func endOfComment(_ bytes: [UInt8], from start: Int) -> Int {
      var index = start
      while index + 2 < bytes.count {
        if bytes[index] == UInt8(ascii: "-"), bytes[index + 1] == UInt8(ascii: "-"),
          bytes[index + 2] == UInt8(ascii: ">")
        {
          return index + 3
        }
        index += 1
      }
      return bytes.count
    }
  }

  private static let named: [String: Unicode.Scalar] = [
    "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}",
  ]

  /// The character an entity at `start` (a `&`) stands for, and where it ends; `nil` when it is
  /// not one, and the `&` is then text.
  private static func entity(_ bytes: [UInt8], at start: Int) -> (Unicode.Scalar, Int)? {
    var index = start + 1
    let limit = min(bytes.count, start + 12)
    while index < limit, bytes[index] != UInt8(ascii: ";") { index += 1 }
    guard index < limit, index > start + 1 else { return nil }
    let body = String(decoding: bytes[(start + 1)..<index], as: UTF8.self)
    let end = index + 1
    if body.hasPrefix("#") {
      let digits = body.dropFirst()
      let value =
        digits.first == "x" || digits.first == "X"
        ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
      guard let value, let scalar = Unicode.Scalar(value) else { return nil }
      return (scalar, end)
    }
    return named[body].map { ($0, end) }
  }

  /// An HTML document holding `text`, escaped, its lines kept.
  static func document(text: String) -> String {
    var escaped = ""
    escaped.reserveCapacity(text.utf8.count)
    for character in text {
      switch character {
      case "&": escaped += "&amp;"
      case "<": escaped += "&lt;"
      case ">": escaped += "&gt;"
      case "\"": escaped += "&quot;"
      default: escaped.append(character)
      }
    }
    return "<html><head></head><body><div style=\"white-space:pre-wrap\">" + escaped
      + "</div></body></html>"
  }
}
