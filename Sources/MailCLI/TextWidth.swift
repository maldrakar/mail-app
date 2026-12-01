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

  /// `text` safe to print on a terminal: control characters (escape sequences, line breaks,
  /// tabs) become spaces and bidirectional overrides are removed, so a subject cannot move the
  /// cursor, change colours or reorder what is shown.
  ///
  /// - Parameter keepingLineBreaks: Keep line feeds (for multi-line messages); carriage
  ///   returns still become spaces.
  static func sanitize(_ text: String, keepingLineBreaks: Bool = false) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      switch scalar.value {
      case 0x0A where keepingLineBreaks: scalars.append(scalar)
      case 0x00...0x1F, 0x7F...0x9F: scalars.append(" ")
      case 0x202A...0x202E, 0x2066...0x2069: continue
      default: scalars.append(scalar)
      }
    }
    return String(scalars)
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
