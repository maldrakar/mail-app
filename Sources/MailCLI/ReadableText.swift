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
///
/// Text the HTML hides by its inline style is left out: under `display: none` or `opacity: 0`,
/// and under `visibility: hidden` (or `collapse`) or a zero font size unless a descendant sets
/// them back. What a style sheet hides, or other tricks (white text, a zero height with hidden
/// overflow, positioning off screen), still shows (see docs/known-limitations.md).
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

  /// Whether an element's content shows, from its inline style and its parent's.
  private struct Shown {
    /// `display: none` or `opacity: 0`: nothing inside shows, whatever it sets, line breaks
    /// included. Hidden by the two below, an element still breaks lines, as its box still takes
    /// its place.
    var removed = false
    /// `visibility: hidden` or `collapse`, until a descendant sets `visible`.
    var invisible = false
    /// A zero font size, until a descendant sets another.
    var zeroSize = false

    var hidden: Bool { removed || invisible || zeroSize }

    /// The state of a child whose inline style declares `style`.
    func child(_ style: [String: String]) -> Shown {
      var shown = self
      if style["display"] == "none" { shown.removed = true }
      if let opacity = style["opacity"] {
        let percent = opacity.hasSuffix("%")
        if let value = Double(percent ? String(opacity.dropLast()) : opacity), value <= 0 {
          shown.removed = true
        }
      }
      if let visibility = style["visibility"] {
        shown.invisible = visibility == "hidden" || visibility == "collapse"
      }
      if let size = style["font-size"] { shown.zeroSize = Self.isZero(size) }
      return shown
    }

    /// Whether a length is zero (`0`, `0px`, `0.0em`, `0%`).
    private static func isZero(_ length: String) -> Bool {
      let number = length.prefix { $0.isNumber || $0 == "." || $0 == "+" || $0 == "-" }
      guard let value = Double(number) else { return false }
      return value == 0
    }
  }

  private struct Open {
    var name: String
    var preformatted: Bool
    var shown: Shown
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
          let closed = stack[position]
          for open in stack[position...].reversed() {
            if skipped.contains(open.name) { skipDepth -= 1 }
            if open.preformatted { preformattedDepth -= 1 }
          }
          stack.removeSubrange(position...)
          if skipDepth == 0, !closed.shown.removed { close(name, &writer) }
          continue
        }
        let shown = (stack.last?.shown ?? Shown()).child(tag.style)
        if skipDepth == 0, !shown.removed { open(name, &writer) }
        guard !tag.selfClosing, !voidElements.contains(name) else { continue }
        let preformatted =
          name == "pre" || name == "textarea" || tag.style["white-space"]?.hasPrefix("pre") == true
        stack.append(Open(name: name, preformatted: preformatted, shown: shown))
        if skipped.contains(name) { skipDepth += 1 }
        if preformatted { preformattedDepth += 1 }
        continue
      }
      index += 1
      guard skipDepth == 0, stack.last?.shown.hidden != true else { continue }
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

  /// A tag at `start` (a `<`): its lower-case name (`nil` for a comment or a declaration), the
  /// declarations of its `style` attribute, whether it ends with `/>`, and where it ends.
  private struct Tag {
    var name: String?
    var closing: Bool
    var selfClosing: Bool
    var style: [String: String]
    var end: Int

    static func read(_ bytes: [UInt8], at start: Int) -> Tag? {
      var index = start + 1
      guard index < bytes.count else { return nil }
      if bytes[index] == UInt8(ascii: "!") || bytes[index] == UInt8(ascii: "?") {
        let isComment =
          index + 2 < bytes.count && bytes[index + 1] == UInt8(ascii: "-")
          && bytes[index + 2] == UInt8(ascii: "-")
        let end = isComment ? endOfComment(bytes, from: index + 3) : endOfTag(bytes, from: index)
        return Tag(name: nil, closing: false, selfClosing: true, style: [:], end: end)
      }
      let closing = bytes[index] == UInt8(ascii: "/")
      if closing { index += 1 }
      let nameStart = index
      while index < bytes.count, isNameByte(bytes[index]) { index += 1 }
      guard index > nameStart else { return nil }
      let name = String(decoding: bytes[nameStart..<index], as: UTF8.self).lowercased()
      var tag = Tag(name: name, closing: closing, selfClosing: false, style: [:], end: index)
      // Attributes: a name, then `=` and a value, quoted or not, or no value.
      while index < bytes.count {
        let byte = bytes[index]
        if byte == UInt8(ascii: ">") {
          index += 1
          break
        }
        if isSpace(byte) {
          index += 1
          continue
        }
        if byte == UInt8(ascii: "/") {
          tag.selfClosing = index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: ">")
          index += 1
          continue
        }
        tag.selfClosing = false
        let attributeStart = index
        while index < bytes.count, !isSpace(bytes[index]), bytes[index] != UInt8(ascii: "="),
          bytes[index] != UInt8(ascii: ">"), bytes[index] != UInt8(ascii: "/")
        {
          index += 1
        }
        if index == attributeStart { index += 1 }  // A stray `=`.
        let attribute = String(decoding: bytes[attributeStart..<index], as: UTF8.self).lowercased()
        while index < bytes.count, isSpace(bytes[index]) { index += 1 }
        guard index < bytes.count, bytes[index] == UInt8(ascii: "=") else { continue }
        index += 1
        while index < bytes.count, isSpace(bytes[index]) { index += 1 }
        let value: ArraySlice<UInt8>
        if index < bytes.count,
          bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'")
        {
          let quote = bytes[index]
          let valueStart = index + 1
          var end = valueStart
          while end < bytes.count, bytes[end] != quote { end += 1 }
          value = bytes[valueStart..<end]
          index = min(end + 1, bytes.count)
        } else {
          let valueStart = index
          while index < bytes.count, !isSpace(bytes[index]), bytes[index] != UInt8(ascii: ">") {
            index += 1
          }
          value = bytes[valueStart..<index]
        }
        if attribute == "style" {
          tag.style = declarations(String(decoding: value, as: UTF8.self))
        }
      }
      tag.end = index
      return tag
    }

    /// The declarations of an inline style, by property, in lower case without white space or
    /// `!important`; the last of a property wins.
    private static func declarations(_ style: String) -> [String: String] {
      var declarations: [String: String] = [:]
      for declaration in style.split(separator: ";") {
        guard let colon = declaration.firstIndex(of: ":") else { continue }
        let property = String(declaration[..<colon].filter { !$0.isWhitespace }).lowercased()
        var value = String(
          declaration[declaration.index(after: colon)...].filter {
            !$0.isWhitespace
          }
        ).lowercased()
        if value.hasSuffix("!important") { value.removeLast("!important".count) }
        declarations[property] = value
      }
      return declarations
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
      byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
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
