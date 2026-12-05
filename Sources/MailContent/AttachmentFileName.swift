/// The file name an attachment is given, by the command-line client and the app alike. The
/// sender chooses an attachment's name, so it is made safe for any folder it is written into:
/// a single file name (never a path), never hidden, never empty, `.` or `..`, never a name
/// Windows reserves, at most ``maximumBytes`` bytes, without characters that are invisible or
/// that could hide or reorder its extension, and with the characters other systems forbid
/// replaced.
public enum AttachmentFileName {
  /// The longest name, in UTF-8 bytes (file systems allow 255; the rest leaves room for a
  /// number a client adds, `name (2).pdf`).
  public static let maximumBytes = 200

  /// The longest extension, in UTF-8 bytes with its dot, that a name cut to
  /// ``maximumBytes`` keeps.
  public static let maximumSuffixBytes = 17

  /// A safe name for an attachment called `fileName` (`nil` when it has none), the
  /// `index`-th of its message (from 1):
  /// - only what follows the last `/` or `\` is kept, so a name is never a path;
  /// - control characters, Unicode format characters, every default-ignorable code point
  ///   (zero-width characters, bidirectional controls, variation selectors, Hangul fillers, tag
  ///   characters and the like), line and paragraph separators and private-use characters are
  ///   removed;
  /// - `: < > " | ? *` become `_`;
  /// - white space and dots at either end are removed (never hidden, never `.` or `..`);
  /// - a name left empty becomes ``fallback(index:mediaType:)``;
  /// - a name Windows reserves (`CON`, `PRN`, `AUX`, `NUL`, `COM1` to `COM9`, `LPT1` to `LPT9`,
  ///   with any extension) gets a leading `_`;
  /// - a name over ``maximumBytes`` is cut between Unicode scalars, keeping its extension when
  ///   that is at most ``maximumSuffixBytes``, never to an empty stem or a leading dot.
  public static func safe(_ fileName: String?, index: Int, mediaType: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in (fileName ?? "").unicodeScalars {
      switch scalar.value {
      case 0x2F, 0x5C:  // A path separator: only what follows the last one is kept.
        scalars.removeAll()
      case 0x22, 0x2A, 0x3A, 0x3C, 0x3E, 0x3F, 0x7C:  // " * : < > ? |
        scalars.append("_")
      case _ where isRemoved(scalar):
        continue
      default:
        scalars.append(scalar)
      }
    }
    let name = trimmed(String(scalars))
    guard !name.isEmpty else { return fallback(index: index, mediaType: mediaType) }
    // The cut can leave a reserved name (`CON` and spaces it trims), so it is checked last; the
    // `_` it adds can take the name over the limit again, and a second cut keeps that `_`.
    let short = limited(name)
    return isReserved(short) ? limited("_" + short) : short
  }

  /// `name` cut to ``maximumBytes`` when it is longer.
  private static func limited(_ name: String) -> String {
    guard name.utf8.count > maximumBytes else { return name }
    let (stem, suffix) = split(name)
    let cut = prefix(stem, bytes: maximumBytes - suffix.utf8.count)
    return (cut.isEmpty ? "attachment" : cut) + suffix
  }

  /// Whether `scalar` is left out of a name: invisible, or able to hide or reorder what
  /// follows it.
  static func isRemoved(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    // Bidirectional controls and Hangul fillers, named although default-ignorable below.
    case 0x061C, 0x115F, 0x1160, 0x180E, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x206F,
      0x3164, 0xFEFF, 0xFFA0, 0xE0000...0xE0FFF:
      return true
    default:
      break
    }
    if scalar.properties.isDefaultIgnorableCodePoint { return true }
    switch scalar.properties.generalCategory {
    case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate:
      return true
    default:
      return false
    }
  }

  /// `name` without white space and dots at either end.
  static func trimmed(_ name: String) -> String {
    let scalars = Array(name.unicodeScalars)
    func trimmable(_ scalar: Unicode.Scalar) -> Bool {
      scalar == "." || scalar.properties.isWhitespace
    }
    guard let first = scalars.firstIndex(where: { !trimmable($0) }),
      let last = scalars.lastIndex(where: { !trimmable($0) })
    else { return "" }
    return String(String.UnicodeScalarView(scalars[first...last]))
  }

  /// Whether Windows reserves `name` for a device, with or without an extension.
  static func isReserved(_ name: String) -> Bool {
    let stem = name.split(separator: ".", maxSplits: 1).first.map(String.init) ?? name
    let upper = trimmed(stem).uppercased()
    if ["CON", "PRN", "AUX", "NUL"].contains(upper) { return true }
    guard upper.count == 4, upper.hasPrefix("COM") || upper.hasPrefix("LPT"),
      let digit = upper.last, ("1"..."9").contains(digit)
    else { return false }
    return true
  }

  /// The longest start of `text` of at most `bytes` UTF-8 bytes (whole Unicode scalars, so a
  /// long grapheme cluster is cut too), without white space or dots at either end.
  public static func prefix(_ text: String, bytes limit: Int) -> String {
    var kept = String.UnicodeScalarView()
    var bytes = 0
    for scalar in text.unicodeScalars {
      bytes += UTF8.width(scalar)
      if bytes > limit { break }
      kept.append(scalar)
    }
    return trimmed(String(kept))
  }

  /// A name's stem and its extension with the dot (`""` when it has none, or one longer than
  /// ``maximumSuffixBytes``).
  public static func split(_ name: String) -> (stem: String, suffix: String) {
    let scalars = name.unicodeScalars
    guard let dot = scalars.lastIndex(of: "."), dot != scalars.startIndex else {
      return (name, "")
    }
    let suffix = String(scalars[dot...])
    guard suffix.utf8.count <= maximumSuffixBytes else { return (name, "") }
    return (String(scalars[..<dot]), suffix)
  }

  /// The name of an attachment without one (or with one that leaves nothing):
  /// `attachment-INDEX`, with an extension for common types.
  public static func fallback(index: Int, mediaType: String) -> String {
    let extensions = [
      "application/pdf": ".pdf", "application/zip": ".zip", "image/png": ".png",
      "image/jpeg": ".jpg", "image/gif": ".gif", "text/plain": ".txt", "text/html": ".html",
      "text/calendar": ".ics", "message/rfc822": ".eml", "message/global": ".eml",
    ]
    return "attachment-\(index)\(extensions[mediaType] ?? "")"
  }
}
