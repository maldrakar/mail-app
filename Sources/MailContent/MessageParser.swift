import Foundation

/// Reads a stored message (RFC 5322 with MIME) into a ``ReadableMessage`` (0021).
///
/// Parsing never fails: malformed input yields plain text or an attachment, and the work is
/// bounded by ``Limits``. The parser records where each part's content lies in the data it was
/// given and copies none of it, except the top-level header fields and the text of the body to
/// show; attachments are decoded only when asked for (``MessagePart/decodedData()``). Give it the
/// stored file mapped (`MessageBody.mappedData()`), so that a large message is not read into
/// memory to be parsed.
public struct MessageParser: Sendable {
  /// How deep multiparts may nest. A multipart deeper than this is listed as an attachment.
  public static let defaultMaximumDepth = 32
  /// How many parts a message may have, counting multiparts and the message itself. Parts
  /// beyond this are left out.
  public static let defaultMaximumParts = 1_000
  /// How many bytes of a header block are read into fields. Fields beyond this are left out;
  /// the content after the header is still found.
  public static let defaultMaximumHeaderBytes = 256 * 1_024
  /// How many fields of a header block are kept.
  public static let defaultMaximumHeaderFields = 1_000

  /// Bounds on the work and memory that one message may cost.
  public struct Limits: Sendable, Hashable {
    public var maximumDepth: Int
    public var maximumParts: Int
    public var maximumHeaderBytes: Int
    public var maximumHeaderFields: Int

    /// Creates limits.
    public init(
      maximumDepth: Int = MessageParser.defaultMaximumDepth,
      maximumParts: Int = MessageParser.defaultMaximumParts,
      maximumHeaderBytes: Int = MessageParser.defaultMaximumHeaderBytes,
      maximumHeaderFields: Int = MessageParser.defaultMaximumHeaderFields
    ) {
      self.maximumDepth = maximumDepth
      self.maximumParts = maximumParts
      self.maximumHeaderBytes = maximumHeaderBytes
      self.maximumHeaderFields = maximumHeaderFields
    }
  }

  /// The longest boundary accepted (RFC 2046 allows 70 characters).
  static let maximumBoundaryLength = 200

  /// The bounds used.
  public var limits: Limits
  /// Decodes the charsets that the built-in tables lack; `nil` for the built-in tables only.
  public var additionalCharsets: (any CharsetDecoder)?

  /// Creates a parser.
  public init(limits: Limits = Limits(), additionalCharsets: (any CharsetDecoder)? = nil) {
    self.limits = limits
    self.additionalCharsets = additionalCharsets
  }

  /// Reads a message. Offsets in the result (``MessagePart/contentRange``) count from the start
  /// of `data`.
  public func parse(_ data: Data) -> ReadableMessage {
    data.withUnsafeBytes { bytes in
      var builder = TreeBuilder(bytes: bytes, limits: limits, additional: additionalCharsets)
      let (root, header) = builder.root()
      var fields: [HeaderField] = []
      fields.reserveCapacity(header.fields.count)
      for field in header.fields {
        fields.append(
          HeaderField(
            name: String(
              decoding: UnsafeRawBufferPointer(rebasing: bytes[field.name]), as: UTF8.self),
            rawValue: Array(bytes[field.value])))
      }
      var selection = BodySelection(
        bytes: bytes, source: data, additional: additionalCharsets, problems: builder.problems)
      selection.select(root)
      return ReadableMessage(
        headerFields: fields, additional: additionalCharsets, selection: selection)
    }
  }

  /// Reads the message that a `message/rfc822` part holds, or `nil` when the part is not a
  /// message (see ``MessagePart/isMessage``).
  public func parse(_ part: MessagePart) -> ReadableMessage? {
    guard part.isMessage else { return nil }
    return parse(part.decodedData())
  }
}

/// What went wrong while reading a message. None of these stops the message from being read.
public enum ParseProblem: Sendable, Hashable {
  /// A multipart nested deeper than ``MessageParser/Limits/maximumDepth``: listed as an
  /// attachment.
  case depthLimitReached
  /// More parts than ``MessageParser/Limits/maximumParts``: the rest were left out.
  case partLimitReached
  /// A header block beyond ``MessageParser/Limits/maximumHeaderBytes`` or
  /// ``MessageParser/Limits/maximumHeaderFields``: the rest of its fields were left out.
  case headerLimitReached
  /// A multipart without a boundary parameter: read as plain text.
  case missingBoundary
  /// A multipart whose boundary does not occur in it: read as plain text.
  case boundaryNotFound
  /// A multipart without its closing boundary: its last part runs to the end.
  case missingFinalBoundary
  /// A text part in a charset neither the built-in tables nor the additional decoder know:
  /// read as UTF-8 when valid, otherwise as Windows-1252.
  case unknownCharset(String)
  /// A part in a transfer encoding this parser does not know: listed as an attachment, its
  /// content as stored.
  case unknownTransferEncoding(String)
}

/// One part as the tree builder found it.
struct PartNode {
  var type: String
  var subtype: String
  var contentType: StructuredValue
  var disposition: StructuredValue?
  var encoding: TransferEncoding
  var contentID: String?
  var description: String?
  /// The encoded content: the bytes after the part's header.
  var content: Range<Int>
  /// The parts of a multipart that was split; empty for every other part.
  var children: [PartNode] = []
  /// Whether this is a multipart that was split into ``children``.
  var isSplitMultipart = false

  var mediaType: String { type + "/" + subtype }
}

/// Builds the part tree within the limits.
struct TreeBuilder {
  let bytes: UnsafeRawBufferPointer
  let limits: MessageParser.Limits
  let additional: (any CharsetDecoder)?
  private(set) var problems: [ParseProblem] = []
  private var partCount = 0

  init(
    bytes: UnsafeRawBufferPointer, limits: MessageParser.Limits, additional: (any CharsetDecoder)?
  ) {
    self.bytes = bytes
    self.limits = limits
    self.additional = additional
  }

  mutating func root() -> (PartNode, HeaderBlock) {
    part(in: 0..<bytes.count, depth: 0, defaultType: ("text", "plain"))
  }

  private mutating func note(_ problem: ParseProblem) {
    if !problems.contains(problem) { problems.append(problem) }
  }

  private mutating func part(
    in range: Range<Int>, depth: Int, defaultType: (String, String)
  ) -> (PartNode, HeaderBlock) {
    partCount += 1
    let header = HeaderBlock(
      bytes, range: range, maximumBytes: limits.maximumHeaderBytes,
      maximumFields: limits.maximumHeaderFields)
    if header.truncated { note(.headerLimitReached) }
    var node = node(header: header, content: header.bodyStart..<range.upperBound, defaultType)
    if case .unknown(let name) = node.encoding { note(.unknownTransferEncoding(name)) }
    guard node.type == "multipart" else { return (node, header) }
    guard depth < limits.maximumDepth else {
      note(.depthLimitReached)
      return (node, header)
    }
    guard let boundary = node.contentType.rawParameter("boundary"), !boundary.isEmpty,
      boundary.count <= MessageParser.maximumBoundaryLength
    else {
      note(.missingBoundary)
      node.type = "text"
      node.subtype = "plain"
      return (node, header)
    }
    let split = MultipartSplitter.split(
      bytes, range: node.content, boundary: boundary,
      maximumParts: max(0, limits.maximumParts - partCount))
    guard split.found else {
      note(.boundaryNotFound)
      node.type = "text"
      node.subtype = "plain"
      return (node, header)
    }
    if split.limited { note(.partLimitReached) }
    if !split.closed && !split.limited { note(.missingFinalBoundary) }
    let childDefault = node.subtype == "digest" ? ("message", "rfc822") : ("text", "plain")
    node.isSplitMultipart = true
    for range in split.parts {
      guard partCount < limits.maximumParts else {
        note(.partLimitReached)
        break
      }
      node.children.append(part(in: range, depth: depth + 1, defaultType: childDefault).0)
    }
    return (node, header)
  }

  private func node(header: HeaderBlock, content: Range<Int>, _ defaultType: (String, String))
    -> PartNode
  {
    var contentType: [UInt8]?
    var encoding: [UInt8]?
    var disposition: [UInt8]?
    var contentID: [UInt8]?
    var description: [UInt8]?
    for field in header.fields {
      let name = field.name
      guard name.count > 8, HeaderBlock.name(bytes, name.prefix(8), is: Self.contentPrefix) else {
        continue
      }
      func value() -> [UInt8] { Array(bytes[field.value]) }
      if contentType == nil, HeaderBlock.name(bytes, name, is: Self.contentTypeName) {
        contentType = value()
      } else if encoding == nil, HeaderBlock.name(bytes, name, is: Self.encodingName) {
        encoding = value()
      } else if disposition == nil, HeaderBlock.name(bytes, name, is: Self.dispositionName) {
        disposition = value()
      } else if contentID == nil, HeaderBlock.name(bytes, name, is: Self.idName) {
        contentID = value()
      } else if description == nil, HeaderBlock.name(bytes, name, is: Self.descriptionName) {
        description = value()
      }
    }
    let parsedType = StructuredValue(contentType ?? [])
    var type = defaultType.0
    var subtype = defaultType.1
    let typeParts = parsedType.value.split(separator: "/", maxSplits: 1).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    if typeParts.count == 2, !typeParts[0].isEmpty, !typeParts[1].isEmpty {
      type = typeParts[0]
      subtype = typeParts[1]
    } else if !parsedType.value.isEmpty {
      // Unreadable: RFC 2045 says text/plain.
      type = "text"
      subtype = "plain"
    }
    return PartNode(
      type: type, subtype: subtype, contentType: parsedType,
      disposition: disposition.map { StructuredValue($0) },
      encoding: TransferEncoding(
        headerValue: encoding.map { String(decoding: HeaderText.unfold($0), as: UTF8.self) }),
      contentID: contentID.flatMap(Self.contentID),
      description: description.map {
        HeaderText.decode($0, additional: additional).trimmingASCIIWhitespace()
      },
      content: content)
  }

  /// A Content-ID without its angle brackets and white space.
  static func contentID(_ raw: [UInt8]) -> String? {
    var text = HeaderText.plainText(HeaderText.unfold(raw)).trimmingASCIIWhitespace()
    if text.hasPrefix("<") { text.removeFirst() }
    if text.hasSuffix(">") { text.removeLast() }
    text = text.trimmingASCIIWhitespace()
    return text.isEmpty ? nil : text
  }

  private static let contentPrefix = Array("content-".utf8)
  private static let contentTypeName = Array("content-type".utf8)
  private static let encodingName = Array("content-transfer-encoding".utf8)
  private static let dispositionName = Array("content-disposition".utf8)
  private static let idName = Array("content-id".utf8)
  private static let descriptionName = Array("content-description".utf8)
}

/// Splits a multipart's content at its boundary lines (RFC 2046).
enum MultipartSplitter {
  struct Result {
    /// The parts' ranges, without the line break before each boundary line.
    var parts: [Range<Int>] = []
    /// Whether any boundary line was found.
    var found = false
    /// Whether the closing boundary (`--boundary--`) was found.
    var closed = false
    /// Whether splitting stopped at the part limit.
    var limited = false
  }

  /// A boundary line is `--boundary` at the start of a line, optionally followed by `--` (the
  /// closing one), then only white space. Text before the first boundary line (the preamble)
  /// and after the closing one (the epilogue) is not a part. Without a closing line, the last
  /// part runs to the end. At most `maximumParts` parts are returned.
  static func split(
    _ bytes: UnsafeRawBufferPointer, range: Range<Int>, boundary: [UInt8], maximumParts: Int
  ) -> Result {
    var result = Result()
    var position = range.lowerBound
    var partStart: Int?
    let end = range.upperBound
    while position < end {
      let line = Lines.line(in: bytes, from: position, end: end)
      if let closing = boundaryLine(bytes, line: position..<line.contentEnd, boundary: boundary) {
        result.found = true
        if let start = partStart {
          result.parts.append(start..<lineBreakStart(bytes, before: position, notBefore: start))
        }
        if closing {
          result.closed = true
          return result
        }
        if result.parts.count >= maximumParts {
          result.limited = true
          return result
        }
        partStart = line.next
      }
      position = line.next
    }
    if let start = partStart { result.parts.append(start..<end) }
    return result
  }

  /// Whether the line is a boundary line: `nil` when not, `true` for the closing one.
  private static func boundaryLine(
    _ bytes: UnsafeRawBufferPointer, line: Range<Int>, boundary: [UInt8]
  ) -> Bool? {
    guard line.count >= boundary.count + 2, bytes[line.lowerBound] == ASCII.dash,
      bytes[line.lowerBound + 1] == ASCII.dash
    else { return nil }
    var index = line.lowerBound + 2
    for byte in boundary {
      guard bytes[index] == byte else { return nil }
      index += 1
    }
    var closing = false
    if index + 1 < line.upperBound, bytes[index] == ASCII.dash, bytes[index + 1] == ASCII.dash {
      closing = true
      index += 2
    }
    while index < line.upperBound {
      guard bytes[index] == ASCII.space || bytes[index] == ASCII.tab else { return nil }
      index += 1
    }
    return closing
  }

  /// Where the line break that ends at `lineStart` starts (it belongs to the boundary line).
  private static func lineBreakStart(
    _ bytes: UnsafeRawBufferPointer, before lineStart: Int, notBefore start: Int
  ) -> Int {
    var end = lineStart
    if end > start, bytes[end - 1] == ASCII.lf { end -= 1 }
    if end > start, bytes[end - 1] == ASCII.cr { end -= 1 }
    return end
  }
}
