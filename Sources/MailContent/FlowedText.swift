/// Text line handling for display.
enum DisplayText {
  /// The text with CRLF pairs as LF.
  static func normalizingLineBreaks(_ text: String) -> String {
    guard text.utf8.contains(ASCII.cr) else { return text }
    var result = String.UnicodeScalarView()
    var pendingCR = false
    for scalar in text.unicodeScalars {
      if pendingCR, scalar != "\n" { result.append("\r") }
      pendingCR = scalar == "\r"
      if !pendingCR { result.append(scalar) }
    }
    if pendingCR { result.append("\r") }
    return String(result)
  }

  /// Unfolds format=flowed text (RFC 3676), given with LF line breaks: a line ending in a space
  /// (other than the signature separator `-- `) continues on the next line of the same quote
  /// depth; space-stuffing is removed; with DelSp=yes the space before a soft break is deleted.
  /// Quoted lines keep their quote marks as `> ` per depth level.
  static func unflowed(_ text: String, deleteSpace: Bool) -> String {
    var output: [Substring] = []
    var paragraph = ""
    var paragraphDepth: Int?
    func emit() {
      guard let depth = paragraphDepth else { return }
      let prefix = depth > 0 ? String(repeating: ">", count: depth) + " " : ""
      output.append(Substring(prefix + paragraph))
      paragraph = ""
      paragraphDepth = nil
    }
    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
      var line = rawLine
      var depth = 0
      while line.first == ">" {
        depth += 1
        line = line.dropFirst()
      }
      if line.first == " " { line = line.dropFirst() }
      let isSoft = line.hasSuffix(" ") && line != "-- "
      if paragraphDepth != nil, paragraphDepth != depth { emit() }
      paragraphDepth = depth
      if isSoft && deleteSpace {
        paragraph += line.dropLast()
      } else {
        paragraph += line
      }
      if !isSoft { emit() }
    }
    emit()
    return output.joined(separator: "\n")
  }
}
