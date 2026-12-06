import Foundation
import MailModel

/// A message read for display: its decoded headers, the body to show, inline parts and
/// attachments. Made by ``MessageParser``.
public struct ReadableMessage: Sendable {
  /// Every header field of the message, in order (up to the parser's header limits).
  public let headerFields: [HeaderField]
  /// The decoded Subject.
  public let subject: String?
  /// The From addresses.
  public let from: [EmailAddress]
  /// The To addresses.
  public let to: [EmailAddress]
  /// The Cc addresses.
  public let cc: [EmailAddress]
  /// The Date, or `nil` when absent or unreadable.
  public let date: Date?
  /// The Message-ID as written, with its angle brackets.
  public let messageID: String?
  /// The HTML body, decoded (not sanitised): the HTML part of a multipart/alternative, or a
  /// message's only HTML part.
  public let html: String?
  /// The plain-text body, decoded, with LF line breaks and format=flowed unfolded.
  public let plainText: String?
  /// The parts the HTML body can show in place: the images among the other parts of a
  /// multipart/related whose root is the body, with a Content-ID, not marked as attachments.
  /// Which of them it does show is known once the HTML is sanitised: see
  /// ``parts(showing:)``.
  public let inlineCandidates: [MessagePart]
  /// Every part that is not the body, in the order of the message: attachments, attached
  /// messages, parts that cannot be shown as text, and the ``inlineCandidates``, which are
  /// listed too until it is known that the HTML shows them (``parts(showing:)``).
  public let attachments: [MessagePart]
  /// For each of ``attachments``, whether it is one of the ``inlineCandidates``.
  private let isCandidate: [Bool]
  /// What went wrong while reading; empty for a well-formed message.
  public let problems: [ParseProblem]

  private let additional: (any CharsetDecoder)?

  init(
    headerFields: [HeaderField], additional: (any CharsetDecoder)?, selection: BodySelection
  ) {
    self.headerFields = headerFields
    self.additional = additional
    func first(_ name: String) -> [UInt8]? {
      headerFields.first { $0.name.lowercased() == name }?.rawValue
    }
    func addresses(_ name: String) -> [EmailAddress] {
      first(name).map { AddressList.parse($0, additional: additional) } ?? []
    }
    func plain(_ raw: [UInt8]) -> String {
      HeaderText.plainText(HeaderText.unfold(raw)).trimmingASCIIWhitespace()
    }
    subject = first("subject").map {
      HeaderText.decode($0, additional: additional).trimmingASCIIWhitespace()
    }
    from = addresses("from")
    to = addresses("to")
    cc = addresses("cc")
    date = first("date").flatMap { MessageDate.parse(plain($0)) }
    messageID = first("message-id").map(plain).flatMap { $0.isEmpty ? nil : $0 }
    html = selection.html
    plainText = selection.plainText
    attachments = selection.parts.map(\.part)
    isCandidate = selection.parts.map(\.mayBeInline)
    inlineCandidates = selection.parts.filter(\.mayBeInline).map(\.part)
    problems = selection.problems
  }

  /// The body to show: the HTML when there is one, else the plain text.
  public var body: DisplayBody? {
    if let html { return .html(html) }
    if let plainText { return .plain(plainText) }
    return nil
  }

  /// The decoded text of the first header field named `name` (in any case), or `nil`.
  public func header(_ name: String) -> String? {
    let key = name.lowercased()
    guard let field = headerFields.first(where: { $0.name.lowercased() == key }) else {
      return nil
    }
    return text(of: field)
  }

  /// The decoded text of a header field, with the parser's additional charset decoder (unlike
  /// ``HeaderField/text``, which knows the built-in charsets only).
  public func text(of field: HeaderField) -> String {
    field.text(additionalCharsets: additional)
  }

  /// The addresses of an address-list field, read as ``from`` is (names decoded with the
  /// parser's additional charset decoder).
  func addresses(in field: HeaderField) -> [EmailAddress] {
    AddressList.parse(field.rawValue, additional: additional)
  }

  /// The header fields named `name` (in any case), in order.
  public func headerFields(named name: String) -> [HeaderField] {
    let key = name.lowercased()
    return headerFields.filter { $0.name.lowercased() == key }
  }

  /// The part with this Content-ID, among the inline candidates first, then the other parts.
  /// Takes the ID as a message gives it (`<id>`), bare, or as a `cid:` address
  /// (percent-encoded, RFC 2392). The exact ID wins over one that differs in case.
  public func part(contentID: String) -> MessagePart? {
    partIndex(Self.key(contentID)).map { attachments[$0] }
  }

  /// The inline parts and the attachments, once the sanitised HTML says which images it
  /// shows: `addresses` is ``SanitizedHTML/inlineImages``. An inline candidate is an inline
  /// part when one of the addresses names it (as ``part(contentID:)``, which the web view
  /// uses, finds it); every other part is an attachment, in the order of the message. So no
  /// part is ever neither shown nor listed (an image a `<style>` element shows is both).
  public func parts(showing addresses: Set<String>) -> (
    inline: [MessagePart], attachments: [MessagePart]
  ) {
    guard !addresses.isEmpty, !inlineCandidates.isEmpty else { return ([], attachments) }
    var exact: [String: Int] = [:]
    var folded: [String: Int] = [:]
    for index in lookupOrder {
      guard let id = attachments[index].contentID else { continue }
      if exact[id] == nil { exact[id] = index }
      if folded[id.lowercased()] == nil { folded[id.lowercased()] = index }
    }
    var shown = Set<Int>()
    for address in addresses {
      let id = Self.key(address)
      if let index = exact[id] ?? folded[id.lowercased()], isCandidate[index] {
        shown.insert(index)
      }
    }
    var inline: [MessagePart] = []
    var listed: [MessagePart] = []
    for (index, part) in attachments.enumerated() {
      if shown.contains(index) { inline.append(part) } else { listed.append(part) }
    }
    return (inline, listed)
  }

  /// The indices of ``attachments`` in the order ``part(contentID:)`` searches them.
  private var lookupOrder: [Int] {
    attachments.indices.filter { isCandidate[$0] } + attachments.indices.filter { !isCandidate[$0] }
  }

  /// The index of the part ``part(contentID:)`` finds for `id` (a ``key(_:)``).
  private func partIndex(_ id: String) -> Int? {
    let order = lookupOrder
    if let index = order.first(where: { attachments[$0].contentID == id }) { return index }
    let folded = id.lowercased()
    return order.first { attachments[$0].contentID?.lowercased() == folded }
  }

  /// A Content-ID as given: bare, `<id>`, or a `cid:` address (percent-encoded); without the
  /// scheme and one pair of angle brackets.
  private static func key(_ contentID: String) -> String {
    var id = contentID.trimmingASCIIWhitespace()
    if id.lowercased().hasPrefix("cid:") {
      id = String(id.dropFirst(4))
      id = id.removingPercentEncoding ?? id
    }
    if id.hasPrefix("<"), id.hasSuffix(">"), id.count >= 2 {
      id = String(id.dropFirst().dropLast())
    }
    return id
  }
}

/// The body to show.
public enum DisplayBody: Sendable, Hashable {
  /// HTML, decoded but not sanitised.
  case html(String)
  /// Plain text.
  case plain(String)
}

/// A part of a message that is not shown as its body text: an attachment, an inline image, an
/// attached message. Its content stays in the parsed data until ``decodedData()`` is asked for.
public struct MessagePart: Sendable {
  /// The media type in lower case, for example `image/png`.
  public let mediaType: String
  /// The file name (Content-Disposition `filename`, else Content-Type `name`), decoded from
  /// RFC 2231 or RFC 2047. As the sender wrote it: it may hold path separators.
  public let fileName: String?
  /// The Content-ID without angle brackets.
  public let contentID: String?
  /// The Content-Description.
  public let description: String?
  /// The disposition in lower case (`inline`, `attachment`), when given.
  public let disposition: String?
  /// The charset parameter, for a text part.
  public let charset: String?
  /// How the content is encoded.
  public let transferEncoding: TransferEncoding
  /// Where the encoded content lies in the data given to the parser, counted from its start.
  public let contentRange: Range<Int>

  /// The parsed data (shared, not copied).
  private let source: Data

  init(
    mediaType: String, fileName: String?, contentID: String?, description: String?,
    disposition: String?, charset: String?, transferEncoding: TransferEncoding,
    contentRange: Range<Int>, source: Data
  ) {
    self.mediaType = mediaType
    self.fileName = fileName
    self.contentID = contentID
    self.description = description
    self.disposition = disposition
    self.charset = charset
    self.transferEncoding = transferEncoding
    self.contentRange = contentRange
    self.source = source
  }

  /// The size of the encoded content in bytes.
  public var encodedSize: Int { contentRange.count }

  /// The decoded size, estimated without decoding: Base64 in lines of 76 characters takes 78
  /// bytes (with CRLF) for every 57 decoded ones; other encodings are counted as stored.
  public var estimatedSize: Int {
    if case .base64 = transferEncoding { return encodedSize / 78 * 57 + encodedSize % 78 * 3 / 4 }
    return encodedSize
  }

  /// Whether the part is an attached message, which ``MessageParser``
  /// reads.
  public var isMessage: Bool { mediaType == "message/rfc822" || mediaType == "message/global" }

  /// The decoded content. Base64 and quoted-printable are decoded into a new buffer, once per
  /// call; other encodings return the stored bytes as a slice of the parsed data, without a
  /// copy, so the result's indices need not start at zero.
  public func decodedData() -> Data {
    let start = source.startIndex + contentRange.lowerBound
    let slice = source[start..<start + contentRange.count]
    if transferEncoding.isIdentity { return slice }
    return slice.withUnsafeBytes { TransferDecoding.data($0, transferEncoding) }
  }

  /// The decoded content in pieces of at most about `maximumChunkSize` bytes, decoded as they
  /// are read: an attachment of any size costs the memory of one piece (and the pages of the
  /// parsed data that the system maps in). The pieces joined are ``decodedData()``.
  ///
  /// Quoted-printable content is split only where its decoding allows (at a line break, or
  /// outside an `=XX` and after no white space); a line with no such place is one piece.
  public func decodedChunks(maximumChunkSize: Int = 64 * 1_024) -> DecodedChunks {
    let start = source.startIndex + contentRange.lowerBound
    return DecodedChunks(
      source: source, range: start..<start + contentRange.count, encoding: transferEncoding,
      maximumChunkSize: max(1, maximumChunkSize))
  }

  /// A part's decoded content, read in pieces; see ``MessagePart/decodedChunks(maximumChunkSize:)``.
  public struct DecodedChunks: Sequence, Sendable {
    let source: Data
    let range: Range<Int>
    let encoding: TransferEncoding
    let maximumChunkSize: Int

    public func makeIterator() -> Iterator {
      Iterator(chunks: self, position: range.lowerBound)
    }

    /// Reads the pieces in order.
    public struct Iterator: IteratorProtocol {
      let chunks: DecodedChunks
      var position: Int
      var base64 = TransferDecoding.Base64State()

      /// The next piece, never empty, or `nil` at the end.
      public mutating func next() -> Data? {
        while position < chunks.range.upperBound {
          let piece = nextPiece()
          if !piece.isEmpty { return piece }
        }
        return nil
      }

      private mutating func nextPiece() -> Data {
        let remaining = chunks.source[position..<chunks.range.upperBound]
        let size = chunks.maximumChunkSize
        switch chunks.encoding {
        case .base64:
          // Every 4 encoded bytes give at most 3; carried bits never make a whole byte more.
          let count = Swift.min(remaining.count, Swift.max(4, size / 3 * 4))
          position += count
          return remaining.prefix(count).withUnsafeBytes { encoded in
            var output = Data(
              count: TransferDecoding.maximumDecodedCount(of: count, chunks.encoding))
            let written = output.withUnsafeMutableBytes { base64.decode(encoded, into: $0) }
            output.count = written
            return output
          }
        case .quotedPrintable:
          return remaining.withUnsafeBytes { encoded in
            let count = TransferDecoding.quotedPrintableSplit(encoded, before: size)
            position += count
            return TransferDecoding.data(
              UnsafeRawBufferPointer(rebasing: encoded[0..<count]), chunks.encoding)
          }
        default:
          let count = Swift.min(remaining.count, size)
          position += count
          return Data(remaining.prefix(count))
        }
      }
    }
  }
}

/// Chooses the body to show and sorts the other parts into inline parts and attachments.
struct BodySelection {
  let bytes: UnsafeRawBufferPointer
  let source: Data
  let additional: (any CharsetDecoder)?
  var problems: [ParseProblem]
  var html: String?
  var plainText: String?
  /// Every part that is not the body, in the order of the message, and whether it is an inline
  /// candidate (``ReadableMessage/inlineCandidates``).
  var parts: [(part: MessagePart, mayBeInline: Bool)] = []

  init(
    bytes: UnsafeRawBufferPointer, source: Data, additional: (any CharsetDecoder)?,
    problems: [ParseProblem]
  ) {
    self.bytes = bytes
    self.source = source
    self.additional = additional
    self.problems = problems
  }

  mutating func select(_ root: PartNode) {
    _ = visit(root, wantsBody: true)
  }

  /// Sorts `node` and its parts; returns whether it supplied the body.
  private mutating func visit(_ node: PartNode, wantsBody: Bool) -> Bool {
    if node.isSplitMultipart {
      switch node.subtype {
      case "alternative": return alternative(node, wantsBody: wantsBody)
      case "related": return related(node, wantsBody: wantsBody)
      default:
        // mixed, and every other multipart: the first part that can be the body is it.
        var supplied = false
        for child in node.children {
          if wantsBody, !supplied, isBodyCandidate(child) {
            supplied = visit(child, wantsBody: true)
          } else {
            _ = visit(child, wantsBody: false)
          }
        }
        return supplied
      }
    }
    if wantsBody, isBodyCandidate(node) {
      let text = text(of: node)
      if node.subtype == "html" { html = text } else { plainText = text }
      return true
    }
    parts.append((part(node), false))
    return false
  }

  /// The HTML part (or the part holding it) when there is one, the plain-text part too; other
  /// renditions that are not text (a calendar, say) are listed as attachments.
  private mutating func alternative(_ node: PartNode, wantsBody: Bool) -> Bool {
    let children = node.children
    guard wantsBody else {
      for child in children { _ = visit(child, wantsBody: false) }
      return false
    }
    let htmlIndex = children.lastIndex { providesHTML($0) }
    let plainIndex = children.lastIndex { isBodyCandidate($0) && isText($0, "plain") }
    var used = Set([htmlIndex, plainIndex].compactMap { $0 })
    var supplied = false
    if let htmlIndex { supplied = visit(children[htmlIndex], wantsBody: true) }
    if let plainIndex {
      plainText = text(of: children[plainIndex])
      supplied = true
    }
    if !supplied, let index = children.lastIndex(where: isBodyCandidate) {
      used.insert(index)
      supplied = visit(children[index], wantsBody: true)
    }
    for (index, child) in children.enumerated() where !used.contains(index) {
      // Another rendition of the same text is not an attachment.
      if isBodyCandidate(child), !child.isSplitMultipart { continue }
      _ = visit(child, wantsBody: false)
    }
    return supplied
  }

  /// The root part (named by the `start` parameter, else the first) is the body. Another part
  /// may be shown in place only when it can be: an image with a Content-ID, not marked as an
  /// attachment (an inline candidate, which the sanitised HTML may or may not show). Every
  /// other part is only an attachment, so that nothing is hidden that no client shows: a PDF
  /// with a Content-ID, say.
  private mutating func related(_ node: PartNode, wantsBody: Bool) -> Bool {
    let children = node.children
    guard !children.isEmpty else { return false }
    let start = node.contentType.rawParameter("start").flatMap(TreeBuilder.contentID)
    let rootIndex = start.flatMap { id in children.firstIndex { $0.contentID == id } } ?? 0
    let supplied = visit(children[rootIndex], wantsBody: wantsBody)
    for (index, child) in children.enumerated() where index != rootIndex {
      if supplied, !child.isSplitMultipart, child.type == "image", !isAttachment(child),
        child.contentID != nil
      {
        parts.append((part(child), true))
      } else {
        _ = visit(child, wantsBody: false)
      }
    }
    return supplied
  }

  private func isAttachment(_ node: PartNode) -> Bool {
    node.disposition?.value == "attachment"
  }

  private func isText(_ node: PartNode, _ subtype: String) -> Bool {
    !node.isSplitMultipart && node.type == "text" && node.subtype == subtype
  }

  /// Whether the part can be (or hold) the body: a split multipart, or a text/plain or
  /// text/html part that is not an attachment and whose encoding is known.
  private func isBodyCandidate(_ node: PartNode) -> Bool {
    if isAttachment(node) { return false }
    if node.isSplitMultipart { return true }
    if case .unknown = node.encoding { return false }
    return isText(node, "plain") || isText(node, "html")
  }

  private func providesHTML(_ node: PartNode) -> Bool {
    guard node.isSplitMultipart else { return isBodyCandidate(node) && isText(node, "html") }
    switch node.subtype {
    case "related":
      guard !node.children.isEmpty else { return false }
      let start = node.contentType.rawParameter("start").flatMap(TreeBuilder.contentID)
      let root = start.flatMap { id in node.children.first { $0.contentID == id } }
      return providesHTML(root ?? node.children[0])
    case "alternative": return node.children.contains { providesHTML($0) }
    default: return false
    }
  }

  /// A text part's content, decoded, with LF line breaks; format=flowed unfolded.
  private mutating func text(of node: PartNode) -> String {
    let encoded = UnsafeRawBufferPointer(rebasing: bytes[node.content])
    let decoded = TransferDecoding.bytes(encoded, node.encoding)
    let charset = node.contentType.parameter("charset", additional: additional)?
      .trimmingASCIIWhitespace()
    let (text, unknown) = BodyTextDecoder(additional: additional).decode(decoded, charset: charset)
    if unknown, let charset, !problems.contains(.unknownCharset(charset)) {
      problems.append(.unknownCharset(charset))
    }
    var result = DisplayText.normalizingLineBreaks(text)
    if node.subtype == "plain",
      node.contentType.parameter("format", additional: nil)?.lowercased() == "flowed"
    {
      let deleteSpace = node.contentType.parameter("delsp", additional: nil)?.lowercased() == "yes"
      result = DisplayText.unflowed(result, deleteSpace: deleteSpace)
    }
    return result
  }

  private func part(_ node: PartNode) -> MessagePart {
    func nonEmpty(_ text: String?) -> String? {
      guard let trimmed = text?.trimmingASCIIWhitespace(), !trimmed.isEmpty else { return nil }
      return trimmed
    }
    let fileName =
      nonEmpty(node.disposition?.parameter("filename", additional: additional))
      ?? nonEmpty(node.contentType.parameter("name", additional: additional))
    return MessagePart(
      mediaType: node.mediaType, fileName: fileName, contentID: node.contentID,
      description: nonEmpty(node.description), disposition: nonEmpty(node.disposition?.value),
      charset: nonEmpty(node.contentType.parameter("charset", additional: additional)),
      transferEncoding: node.encoding, contentRange: node.content, source: source)
  }
}
