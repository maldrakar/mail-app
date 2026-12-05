/// One header field of a message, as it is stored.
public struct HeaderField: Sendable, Hashable {
  /// The field name as written (compare it case-insensitively).
  public var name: String
  /// The value's bytes: everything after the colon, without the white space that starts it and
  /// without the final line break; folding is kept.
  public var rawValue: [UInt8]

  /// Creates a field.
  public init(name: String, rawValue: [UInt8]) {
    self.name = name
    self.rawValue = rawValue
  }

  /// The value unfolded, with RFC 2047 encoded-words decoded and outer white space trimmed.
  ///
  /// Decodes words in the built-in charsets only (``CharsetDecoder`` lists them); a word in any
  /// other charset stays as written, even when the message was parsed with an additional
  /// decoder. ``ReadableMessage/text(of:)`` decodes with the parser's additional decoder, as
  /// ``ReadableMessage/header(_:)`` does.
  public var text: String { text(additionalCharsets: nil) }

  /// The value unfolded, with RFC 2047 encoded-words decoded (in the built-in charsets, then
  /// with `additionalCharsets`) and outer white space trimmed.
  public func text(additionalCharsets: (any CharsetDecoder)?) -> String {
    HeaderText.decode(rawValue, additional: additionalCharsets).trimmingASCIIWhitespace()
  }
}

/// A header block's fields as byte ranges of the source, and where the body after it starts.
struct HeaderBlock {
  struct Field {
    var name: Range<Int>
    var value: Range<Int>
  }

  var fields: [Field] = []
  /// Where the content after the header (and the empty line that ends it) starts.
  var bodyStart: Int
  /// Whether fields were dropped because the block exceeded a limit.
  var truncated = false

  /// Reads the header block at the start of `range`.
  ///
  /// Lines end with CRLF or a bare LF. A line starting with white space continues the field
  /// before it. The block ends at an empty line, or at a line that is not a field (which then
  /// starts the body: a message without a header is all body), or at the end of `range` (a
  /// message with no body). A first line `From ...` (an mbox separator) is skipped. Fields after
  /// `maximumBytes` bytes or `maximumFields` fields are dropped; the block is still read to its
  /// end, so the body is found.
  init(
    _ bytes: UnsafeRawBufferPointer, range: Range<Int>, maximumBytes: Int, maximumFields: Int
  ) {
    bodyStart = range.upperBound
    var position = range.lowerBound
    var current: Field?
    var isFirstLine = true
    func close() {
      if let field = current {
        if fields.count < maximumFields, field.value.upperBound - range.lowerBound <= maximumBytes {
          fields.append(field)
        } else {
          truncated = true
        }
      }
      current = nil
    }
    while position < range.upperBound {
      let line = Lines.line(in: bytes, from: position, end: range.upperBound)
      defer { isFirstLine = false }
      if line.contentEnd == position {
        close()
        bodyStart = line.next
        return
      }
      let first = bytes[position]
      if first == ASCII.space || first == ASCII.tab {
        if let field = current { current?.value = field.value.lowerBound..<line.contentEnd }
        position = line.next
        continue
      }
      guard let field = Self.field(bytes, line: position..<line.contentEnd) else {
        if isFirstLine, Self.isMboxSeparator(bytes, at: position, end: line.contentEnd) {
          position = line.next
          continue
        }
        close()
        bodyStart = position
        return
      }
      close()
      current = field
      position = line.next
    }
    close()
  }

  /// The field that `line` starts, or `nil` when it is not one: a name of printable ASCII
  /// without a colon (white space before the colon is allowed), then a colon.
  private static func field(_ bytes: UnsafeRawBufferPointer, line: Range<Int>) -> Field? {
    var index = line.lowerBound
    while index < line.upperBound, bytes[index] != ASCII.colon {
      let byte = bytes[index]
      guard byte > 0x20, byte < 0x7F else { break }
      index += 1
    }
    var nameEnd = index
    while index < line.upperBound, bytes[index] == ASCII.space || bytes[index] == ASCII.tab {
      index += 1
    }
    guard index < line.upperBound, bytes[index] == ASCII.colon, nameEnd > line.lowerBound else {
      return nil
    }
    nameEnd = min(nameEnd, index)
    var valueStart = index + 1
    while valueStart < line.upperBound,
      bytes[valueStart] == ASCII.space || bytes[valueStart] == ASCII.tab
    {
      valueStart += 1
    }
    return Field(name: line.lowerBound..<nameEnd, value: valueStart..<line.upperBound)
  }

  private static func isMboxSeparator(_ bytes: UnsafeRawBufferPointer, at start: Int, end: Int)
    -> Bool
  {
    let prefix = Array("From ".utf8)
    guard end - start >= prefix.count else { return false }
    return prefix.indices.allSatisfy { bytes[start + $0] == prefix[$0] }
  }

  /// Whether the field's name is `name` (given in lower case), ignoring case.
  static func name(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>, is name: [UInt8]) -> Bool {
    guard range.count == name.count else { return false }
    var offset = 0
    for index in range {
      guard ASCII.lowercased(bytes[index]) == name[offset] else { return false }
      offset += 1
    }
    return true
  }
}

/// Line scanning over CRLF or bare-LF text.
enum Lines {
  /// The line starting at `start`: where its content ends (before CRLF or LF) and where the
  /// next line starts. A line without an end runs to `end`.
  static func line(in bytes: UnsafeRawBufferPointer, from start: Int, end: Int) -> (
    contentEnd: Int, next: Int
  ) {
    var index = start
    while index < end {
      if bytes[index] == ASCII.lf {
        let contentEnd = index > start && bytes[index - 1] == ASCII.cr ? index - 1 : index
        return (contentEnd, index + 1)
      }
      index += 1
    }
    return (end, end)
  }
}

extension String {
  /// The string without leading and trailing spaces, tabs, CRs and LFs.
  func trimmingASCIIWhitespace() -> String {
    let scalars = unicodeScalars
    guard
      let first = scalars.firstIndex(where: { !($0.isASCII && ASCII.isWhitespace(UInt8($0.value))) }
      )
    else { return "" }
    let last = scalars.lastIndex(where: { !($0.isASCII && ASCII.isWhitespace(UInt8($0.value))) })!
    return String(scalars[first...last])
  }
}
