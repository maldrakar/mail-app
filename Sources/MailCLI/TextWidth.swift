/// Text as a terminal shows it: how many columns it takes, cut to a width, and made safe to
/// print (mail headers come from strangers and may hold control characters).
enum TextWidth {
  /// The number of terminal columns `text` takes: wide characters (CJK, Hangul, full-width
  /// forms, emoji) take two, combining marks and other zero-width characters none.
  static func columns(_ text: String) -> Int {
    text.reduce(0) { $0 + columns(of: $1) }
  }

  /// The columns one character (grapheme cluster) takes: 0, 1 or 2.
  static func columns(of character: Character) -> Int {
    var visible = false
    for scalar in character.unicodeScalars {
      if isWide(scalar) { return 2 }
      if !isZeroWidth(scalar) { visible = true }
    }
    return visible ? 1 : 0
  }

  /// `text` cut to at most `width` columns, ending with an ellipsis when something was cut.
  static func truncate(_ text: String, to width: Int) -> String {
    guard width > 0 else { return "" }
    guard columns(text) > width else { return text }
    var result = ""
    var used = 0
    for character in text {
      let size = columns(of: character)
      if used + size > width - 1 { break }
      result.append(character)
      used += size
    }
    return result + "…"
  }

  /// `text` padded with spaces to `width` columns (unchanged when it is wider).
  static func pad(_ text: String, to width: Int) -> String {
    let missing = width - columns(text)
    return missing > 0 ? text + String(repeating: " ", count: missing) : text
  }

  /// `text` safe to print on a terminal, on one line: control characters (C0, DEL and C1, so
  /// escape sequences, tabs and the line breaks LF, CR, VT, FF and NEL) and the line and
  /// paragraph separators (U+2028, U+2029) become spaces, and bidirectional overrides and
  /// isolates are removed, so a subject cannot move the cursor, change colours, start a line of
  /// its own or reorder what is shown.
  static func sanitize(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      switch scalar.value {
      case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029: scalars.append(" ")
      case 0x202A...0x202E, 0x2066...0x2069: continue
      default: scalars.append(scalar)
      }
    }
    return String(scalars)
  }

  /// `text` safe to print on a terminal, keeping its lines: a message's body text. Line breaks
  /// (LF, CR, CRLF, VT, FF, NEL, U+2028, U+2029) become LF; tabs become spaces up to the next
  /// multiple of 8 columns; escape sequences are removed whole (CSI, OSC and the other control
  /// strings, 7-bit and C1, and two-character escapes), so neither their codes nor their
  /// payload (a window title) are shown; every other control character (C0, DEL, C1) and the
  /// bidirectional overrides and isolates are removed. Linear in the text.
  ///
  /// A control string (OSC, DCS, SOS, PM, APC) ends at BEL or ST, as a terminal reads it, or at
  /// the end of its line: an unterminated one hides at most the rest of that line.
  static func sanitizeLines(_ text: String) -> String {
    let scalars = Array(text.unicodeScalars)
    var output = String.UnicodeScalarView()
    var column = 0
    var index = 0
    func newLine() {
      output.append("\n")
      column = 0
    }
    while index < scalars.count {
      let scalar = scalars[index]
      index += 1
      switch scalar.value {
      case 0x0A, 0x0B, 0x0C, 0x85, 0x2028, 0x2029:
        newLine()
      case 0x0D:
        if index < scalars.count, scalars[index] == "\n" { index += 1 }
        newLine()
      case 0x09:
        let spaces = 8 - column % 8
        output.append(contentsOf: repeatElement(" ", count: spaces))
        column += spaces
      case 0x1B:
        index = endOfEscape(scalars, from: index)
      case 0x9B:
        index = endOfControlSequence(scalars, from: index)
      case 0x90, 0x98, 0x9D, 0x9E, 0x9F:
        index = endOfControlString(scalars, from: index)
      case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069:
        continue
      default:
        output.append(scalar)
        column += isWide(scalar) ? 2 : (isZeroWidth(scalar) ? 0 : 1)
      }
    }
    return String(output)
  }

  /// Where an escape sequence that starts with ESC (just before `start`) ends.
  private static func endOfEscape(_ scalars: [Unicode.Scalar], from start: Int) -> Int {
    guard start < scalars.count else { return start }
    switch scalars[start].value {
    case 0x5B:  // ESC [: a control sequence.
      return endOfControlSequence(scalars, from: start + 1)
    case 0x50, 0x58, 0x5D, 0x5E, 0x5F:  // ESC P, X, ], ^, _: a control string.
      return endOfControlString(scalars, from: start + 1)
    case 0x20...0x2F:  // Intermediate bytes, then one final byte (charset designations).
      var index = start
      while index < scalars.count, (0x20...0x2F).contains(scalars[index].value) { index += 1 }
      if index < scalars.count, (0x30...0x7E).contains(scalars[index].value) { index += 1 }
      return index
    case 0x30...0x7E:  // A two-character escape.
      return start + 1
    default:  // ESC alone: only it is removed.
      return start
    }
  }

  /// Where a control sequence (after CSI) ends: parameter bytes, intermediate bytes, then a
  /// final byte. A character that cannot be part of it ends it and is kept.
  private static func endOfControlSequence(_ scalars: [Unicode.Scalar], from start: Int) -> Int {
    var index = start
    while index < scalars.count, (0x30...0x3F).contains(scalars[index].value) { index += 1 }
    while index < scalars.count, (0x20...0x2F).contains(scalars[index].value) { index += 1 }
    if index < scalars.count, (0x40...0x7E).contains(scalars[index].value) { index += 1 }
    return index
  }

  /// Where a control string ends: after BEL, ST (ESC \ or U+009C); before another ESC or a line
  /// break, which are read again.
  private static func endOfControlString(_ scalars: [Unicode.Scalar], from start: Int) -> Int {
    var index = start
    while index < scalars.count {
      switch scalars[index].value {
      case 0x07, 0x9C:
        return index + 1
      case 0x1B:
        let next = index + 1
        return next < scalars.count && scalars[next] == "\\" ? next + 1 : index
      case 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029:
        return index
      default:
        index += 1
      }
    }
    return index
  }

  private static func isZeroWidth(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .nonspacingMark, .enclosingMark, .format: return true
    default: break
    }
    // Variation selectors and the zero-width joiner are covered above (Mn and Cf) except for
    // the Hangul jamo medial vowels and final consonants, which combine with the syllable.
    return (0x1160...0x11FF).contains(scalar.value)
  }

  private static func isWide(_ scalar: Unicode.Scalar) -> Bool {
    if scalar.properties.isEmojiPresentation { return true }
    switch scalar.value {
    case 0x1100...0x115F,  // Hangul jamo initial consonants
      0x2E80...0x303E,  // CJK radicals, Kangxi, CJK symbols and punctuation
      0x3041...0x33FF,  // Hiragana, Katakana, Bopomofo, compatibility
      0x3400...0x4DBF,  // CJK extension A
      0x4E00...0x9FFF,  // CJK unified ideographs
      0xA000...0xA4CF,  // Yi
      0xA960...0xA97F,  // Hangul jamo extended A
      0xAC00...0xD7A3,  // Hangul syllables
      0xF900...0xFAFF,  // CJK compatibility ideographs
      0xFE10...0xFE19,  // vertical forms
      0xFE30...0xFE6F,  // CJK compatibility and small forms
      0xFF00...0xFF60,  // full-width forms
      0xFFE0...0xFFE6,  // full-width signs
      0x1F300...0x1F64F,  // pictographs and emoticons
      0x1F900...0x1F9FF,  // supplemental symbols and pictographs
      0x20000...0x2FFFD,  // CJK extensions B and later
      0x30000...0x3FFFD:
      return true
    default:
      return false
    }
  }
}
