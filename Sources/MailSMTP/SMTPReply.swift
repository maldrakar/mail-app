/// One reply from an SMTP server (RFC 5321 4.2): a three-digit code and one or more lines of text.
public struct SMTPReply: Sendable, Hashable, CustomStringConvertible {
  /// The reply code, 200 to 599.
  public var code: Int
  /// The enhanced status code (RFC 3463) at the start of the first line's text, when the server
  /// sent one whose class matches the reply code's first digit (RFC 2034).
  public var enhancedCode: SMTPEnhancedStatusCode?
  /// The text of each line, without the code and the separator, as the server sent it (an
  /// enhanced code stays in the text). Bytes that are not UTF-8 are replaced.
  public var lines: [String]

  /// Creates a reply value.
  public init(code: Int, enhancedCode: SMTPEnhancedStatusCode? = nil, lines: [String]) {
    self.code = code
    self.enhancedCode = enhancedCode
    self.lines = lines
  }

  /// The lines' text joined with line feeds.
  public var text: String { lines.joined(separator: "\n") }

  /// A 2xx reply: the command succeeded.
  public var isSuccess: Bool { (200..<300).contains(code) }
  /// A 3xx reply: the server waits for more (354 after DATA, 334 during AUTH).
  public var isIntermediate: Bool { (300..<400).contains(code) }
  /// A 4xx reply: refused for now (transient negative completion).
  public var isTemporaryFailure: Bool { (400..<500).contains(code) }
  /// A 5xx reply: refused for good (permanent negative completion).
  public var isPermanentFailure: Bool { (500..<600).contains(code) }

  public var description: String {
    lines.isEmpty ? "\(code)" : lines.map { "\(code) \($0)" }.joined(separator: " / ")
  }
}

/// An enhanced mail system status code (RFC 3463): `class.subject.detail`, for example `5.1.1`.
public struct SMTPEnhancedStatusCode: Sendable, Hashable, CustomStringConvertible {
  /// 2 (success), 4 (persistent transient failure) or 5 (permanent failure).
  public var statusClass: Int
  /// The subject, 0 to 999 (for example 1 for addressing, 5 for the mail delivery protocol).
  public var subject: Int
  /// The detail, 0 to 999.
  public var detail: Int

  /// Creates a code value.
  public init(statusClass: Int, subject: Int, detail: Int) {
    self.statusClass = statusClass
    self.subject = subject
    self.detail = detail
  }

  public var description: String { "\(statusClass).\(subject).\(detail)" }

  /// Reads a code at the start of `text`, followed by a space or the end. `nil` when there is
  /// none, or when its class is not `expectedClass`.
  static func parse(atStartOf text: Substring, expectedClass: Int) -> SMTPEnhancedStatusCode? {
    let token = text.prefix(while: { $0 != " " })
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3,
      parts.allSatisfy({ (1...3).contains($0.count) && $0.allSatisfy(\.isASCIIDigit) }),
      parts[0].count == 1,
      let statusClass = Int(parts[0]), let subject = Int(parts[1]), let detail = Int(parts[2]),
      statusClass == expectedClass, [2, 4, 5].contains(statusClass)
    else { return nil }
    return SMTPEnhancedStatusCode(statusClass: statusClass, subject: subject, detail: detail)
  }
}

extension Character {
  fileprivate var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

/// Assembles replies from the bytes the server sends, within fixed bounds, so a hostile server
/// cannot make memory grow: one line holds at most `maximumLineLength` bytes (without its line
/// end) and one reply at most `maximumLines` lines. Lines end with CRLF; a bare LF is accepted.
///
/// A line that breaks the bounds or the reply syntax (three digits 2xx to 5xx, then a space, a
/// hyphen or the end; every line of a reply with the same code) is a ``ReplyParser/Failure``.
struct ReplyParser {
  /// Why the bytes are not a valid reply.
  struct Failure: Error, Hashable, CustomStringConvertible {
    var description: String
  }

  let maximumLineLength: Int
  let maximumLines: Int
  private var line: [UInt8] = []
  private var code: Int?
  private var lines: [String] = []

  init(maximumLineLength: Int, maximumLines: Int) {
    self.maximumLineLength = maximumLineLength
    self.maximumLines = maximumLines
  }

  /// Whether part of a reply has been read and not finished.
  var isMidReply: Bool { !line.isEmpty || code != nil }

  /// Forgets everything read and not yet returned (STARTTLS: what came after the 220 is never
  /// read as a reply).
  mutating func reset() {
    line.removeAll()
    code = nil
    lines.removeAll()
  }

  /// Consumes bytes from `bytes` starting at `index` up to the end of the next complete reply, and
  /// returns that reply with the index after its last byte; `nil` (and every byte consumed) when
  /// no reply is complete yet.
  mutating func next(
    in bytes: UnsafeRawBufferPointer, from index: Int
  ) throws(Failure) -> (reply: SMTPReply, end: Int)? {
    var position = index
    while position < bytes.count {
      var end = position
      while end < bytes.count, bytes[end] != UInt8(ascii: "\n") { end += 1 }
      let room = maximumLineLength + 1 - line.count  // + 1: a CR before the LF
      if end - position > room {
        throw Failure(description: "a reply line is longer than \(maximumLineLength) bytes")
      }
      line.append(contentsOf: bytes[position..<end])
      guard end < bytes.count else { return nil }
      position = end + 1
      if line.last == UInt8(ascii: "\r") { line.removeLast() }
      if line.count > maximumLineLength {
        throw Failure(description: "a reply line is longer than \(maximumLineLength) bytes")
      }
      let finished = try takeLine()
      if let finished { return (finished, position) }
    }
    return nil
  }

  private mutating func takeLine() throws(Failure) -> SMTPReply? {
    defer { line.removeAll(keepingCapacity: true) }
    guard line.count >= 3,
      (UInt8(ascii: "2")...UInt8(ascii: "5")).contains(line[0]),
      line[1...2].allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) })
    else {
      throw Failure(description: "a reply line does not start with a reply code")
    }
    let lineCode = Int(line[0] - 48) * 100 + Int(line[1] - 48) * 10 + Int(line[2] - 48)
    let last: Bool
    if line.count == 3 {
      last = true
    } else if line[3] == UInt8(ascii: " ") {
      last = true
    } else if line[3] == UInt8(ascii: "-") {
      last = false
    } else {
      throw Failure(description: "a reply code is not followed by a space or a hyphen")
    }
    if let code, code != lineCode {
      throw Failure(description: "a multi-line reply changes its code from \(code) to \(lineCode)")
    }
    if lines.count >= maximumLines {
      throw Failure(description: "a reply has more than \(maximumLines) lines")
    }
    code = lineCode
    lines.append(line.count > 4 ? String(decoding: line[4...], as: UTF8.self) : "")
    guard last else { return nil }
    let enhanced = lines.first.flatMap {
      SMTPEnhancedStatusCode.parse(atStartOf: Substring($0), expectedClass: lineCode / 100)
    }
    let reply = SMTPReply(code: lineCode, enhancedCode: enhanced, lines: lines)
    code = nil
    lines.removeAll()
    return reply
  }
}
