/// The text of an outgoing message as format=flowed lines (RFC 3676, DelSp=no), the inverse of
/// ``DisplayText/unflowed(_:deleteSpace:)``.
enum FlowedWriter {
  /// The length a line aims at, in Unicode scalars, without its CRLF (RFC 3676 4.2 allows up
  /// to 78).
  static let preferredLength = 78

  /// The physical lines of `text`, without line breaks.
  ///
  /// - Line breaks (CRLF, LF or CR) end lines; a final one ends the last line rather than
  ///   starting an empty one, and a last line without one gets one when written.
  /// - A line starting with `>` is quoted: its depth is the number of `>` before anything
  ///   else, and one space after them is part of the quote marks. Each physical line of it is
  ///   written as the marks, a space and its text (empty quoted lines as the marks alone).
  /// - Spaces at the end of a line are removed (RFC 3676 4.2: a fixed line does not end in a
  ///   space), except in the signature separator `-- `, which is left alone.
  /// - A line longer than ``preferredLength`` is broken after spaces (a soft break: the line
  ///   ends with the space, kept as text with DelSp=no). A word too long for a line runs on to
  ///   the next space; a soft line is never `-- ` alone nor all spaces.
  /// - A line of unquoted text that starts with a space, `>` or `From ` is space-stuffed
  ///   (RFC 3676 4.4).
  static func lines(_ text: String) -> [[UInt8]] {
    var result: [[UInt8]] = []
    for line in logicalLines(text) {
      var content = line[...]
      var depth = 0
      while content.first == ">" {
        depth += 1
        content = content.dropFirst()
      }
      if depth > 0, content.first == " " { content = content.dropFirst() }
      if !isSignatureSeparator(content) {
        while content.last == " " { content = content.dropLast() }
      }
      let marks = String(repeating: ">", count: depth)
      if depth > 0, content.isEmpty {
        result.append(Array(marks.utf8))
        continue
      }
      for chunk in chunks(content, prefixLength: depth > 0 ? depth + 1 : 0) {
        var physical = depth > 0 ? marks + " " : (needsStuffing(chunk) ? " " : "")
        physical.unicodeScalars.append(contentsOf: chunk)
        result.append(Array(physical.utf8))
      }
    }
    return result
  }

  /// The lines of `text`, split at CRLF, LF or CR; a final line break ends the last line.
  static func logicalLines(_ text: String) -> [[Unicode.Scalar]] {
    var lines: [[Unicode.Scalar]] = []
    var current: [Unicode.Scalar] = []
    var afterCR = false
    var open = false
    for scalar in text.unicodeScalars {
      if scalar == "\n", afterCR {
        afterCR = false
        continue
      }
      afterCR = scalar == "\r"
      if scalar == "\r" || scalar == "\n" {
        lines.append(current)
        current = []
        open = false
      } else {
        current.append(scalar)
        open = true
      }
    }
    if open { lines.append(current) }
    return lines
  }

  /// The pieces `content` is broken into: every piece but the last ends with a space.
  private static func chunks(_ content: ArraySlice<Unicode.Scalar>, prefixLength: Int)
    -> [ArraySlice<Unicode.Scalar>]
  {
    var result: [ArraySlice<Unicode.Scalar>] = []
    var start = content.startIndex
    let end = content.endIndex
    while true {
      let stuffing = prefixLength == 0 && needsStuffing(content[start...]) ? 1 : 0
      let width = max(1, preferredLength - prefixLength - stuffing)
      guard end - start > width else { break }
      func isBreak(_ index: Int) -> Bool {
        content[index - 1] == " " && content[index] != " "
          && content[start..<index].contains { $0 != " " }
          && !isSignatureSeparator(content[start..<index])
      }
      var cut: Int?
      var index = start + width
      while index > start, cut == nil {
        if isBreak(index) { cut = index }
        index -= 1
      }
      index = start + width + 1
      while cut == nil, index < end {
        if isBreak(index) { cut = index }
        index += 1
      }
      guard let cut else { break }
      result.append(content[start..<cut])
      start = cut
    }
    result.append(content[start..<end])
    return result
  }

  private static func isSignatureSeparator(_ line: ArraySlice<Unicode.Scalar>) -> Bool {
    line.elementsEqual(["-", "-", " "])
  }

  /// Whether an unquoted line must be space-stuffed: it starts with a space, `>` or `From `.
  private static func needsStuffing(_ line: ArraySlice<Unicode.Scalar>) -> Bool {
    guard let first = line.first else { return false }
    return first == " " || first == ">" || line.starts(with: ["F", "r", "o", "m", " "])
  }
}

/// Quoted-printable encoding (RFC 2045 6.7) of text lines.
enum QuotedPrintableWriter {
  /// The longest encoded line, with the `=` of a soft line break (RFC 2045 6.7 (5)).
  static let maximumLength = 76

  /// `line` (without its line break) as encoded lines, each without its CRLF: printable ASCII
  /// other than `=` as itself, spaces and tabs as themselves except at the end of the line,
  /// every other byte as `=XX`; soft line breaks keep lines to 76 characters, never inside an
  /// `=XX`. An `F` that would start an encoded line followed by `rom ` is encoded too, so no
  /// line of the message starts with `From ` (mbox).
  static func encode(_ line: [UInt8]) -> [[UInt8]] {
    var result: [[UInt8]] = []
    var current: [UInt8] = []
    for (index, byte) in line.enumerated() {
      let isLast = index == line.count - 1
      var encoded: [UInt8]
      if byte == ASCII.space || byte == ASCII.tab {
        encoded = isLast ? Hex.escaped(byte, marker: ASCII.equals) : [byte]
      } else if byte > 0x20, byte < 0x7F, byte != ASCII.equals {
        encoded = [byte]
      } else {
        encoded = Hex.escaped(byte, marker: ASCII.equals)
      }
      // Room for the soft break's `=`, except on the last line.
      let limit = isLast ? maximumLength : maximumLength - 1
      if current.count + encoded.count > limit {
        current.append(ASCII.equals)
        result.append(current)
        current = []
      }
      if current.isEmpty, byte == UInt8(ascii: "F"),
        line[index...].starts(with: Array("From ".utf8))
      {
        encoded = Hex.escaped(byte, marker: ASCII.equals)
      }
      current += encoded
    }
    result.append(current)
    return result
  }
}

/// Base64 (RFC 2045 6.8) in lines of 76 characters, encoded a piece at a time.
enum Base64Writer {
  /// The bytes one line holds.
  static let bytesPerLine = 57
  /// The bytes encoded at a time: whole lines, so that each piece but the last fills its
  /// lines. Encoded, with the CRLF before each line, they take at most 65,520 bytes.
  static let bytesPerPiece = bytesPerLine * 840
  /// The longest encoded piece.
  static let encodedPieceLength = 840 * 78

  private static let alphabet = Array(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)

  /// Encodes `input` into `output` (at least ``encodedPieceLength`` bytes) as lines of 76
  /// characters (the last may be shorter), each preceded by a CRLF unless it is the very first
  /// line of the content (`first`); returns the length written. Only the last piece of a
  /// content may hold a number of bytes that is not a multiple of ``bytesPerLine``.
  static func encode(
    _ input: UnsafeRawBufferPointer, first: Bool, into output: UnsafeMutableRawBufferPointer
  ) -> Int {
    var written = 0
    var offset = 0
    alphabet.withUnsafeBufferPointer { alphabet in
      while offset < input.count {
        if offset > 0 || !first {
          output[written] = ASCII.cr
          output[written + 1] = ASCII.lf
          written += 2
        }
        let lineEnd = min(offset + bytesPerLine, input.count)
        while offset < lineEnd {
          let count = min(3, lineEnd - offset)
          let b0 = UInt32(input[offset])
          let b1 = count > 1 ? UInt32(input[offset + 1]) : 0
          let b2 = count > 2 ? UInt32(input[offset + 2]) : 0
          let value = b0 << 16 | b1 << 8 | b2
          output[written] = alphabet[Int(value >> 18 & 0x3F)]
          output[written + 1] = alphabet[Int(value >> 12 & 0x3F)]
          output[written + 2] = count > 1 ? alphabet[Int(value >> 6 & 0x3F)] : ASCII.equals
          output[written + 3] = count > 2 ? alphabet[Int(value & 0x3F)] : ASCII.equals
          written += 4
          offset += count
        }
      }
    }
    return written
  }
}
