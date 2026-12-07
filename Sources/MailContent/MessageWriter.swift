import Foundation
import MailModel

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Writes an ``OutgoingMessage`` as an RFC 5322 message with MIME: the bytes that are sent,
/// and that are filed in Sent.
///
/// - The header holds Date, From, To, Cc (when not empty), Bcc (only with
///   ``Options/includesBcc``), Subject, Message-ID, In-Reply-To and References (when given),
///   MIME-Version and the content fields; nothing that names the app, the device or the host.
///   Text outside ASCII goes as RFC 2047 encoded-words; lines are folded at 78 characters where
///   white space allows and never pass 998 bytes.
/// - The text is `text/plain; charset=utf-8; format=flowed; delsp=no` (RFC 3676), in 7bit
///   when it is ASCII, else in the encoding ``Options/textEncoding`` asks for; in
///   quoted-printable whenever 7bit or 8bit cannot carry it (a line over 998 bytes, a NUL).
/// - With attachments, the message is `multipart/mixed`: the text, then each attachment in
///   Base64, read and encoded a piece at a time.
/// - Every line ends with CRLF. Lines starting with a dot are not dot-stuffed: that is the
///   SMTP client's job.
///
/// Input is checked before anything is written: a CR or LF in any header value or address
/// (which could add header fields), an address that is not an addr-spec, a malformed message
/// id or media type is refused with a ``MessageWriterError``.
///
/// Memory: the header and the text are built in memory; attachments never are. The sink is
/// given at most ``chunkSize`` bytes at a time.
public struct MessageWriter: Sendable {
  /// The most bytes the writer hands its sink at once, and the size of its output buffer.
  public static let chunkSize = 64 * 1_024

  /// The transfer encoding of text that 7bit cannot carry.
  public enum TextEncoding: Sendable, Hashable {
    /// 8bit: only when the server offers 8BITMIME (RFC 6152).
    case eightBit
    /// Quoted-printable: any server.
    case quotedPrintable
  }

  /// How a message is written.
  public struct Options: Sendable, Hashable {
    /// The encoding of text that is not ASCII.
    public var textEncoding: TextEncoding
    /// Whether the Bcc field is written: off for the message sent, on for the copy filed in
    /// Sent.
    public var includesBcc: Bool
    /// The zone of the Date field, in minutes east of UTC, from -1439 to 1439. UTC (`+0000`)
    /// by default, so that a message does not tell where its sender is.
    public var zoneOffsetMinutes: Int

    /// Creates options.
    public init(
      textEncoding: TextEncoding = .quotedPrintable, includesBcc: Bool = false,
      zoneOffsetMinutes: Int = 0
    ) {
      self.textEncoding = textEncoding
      self.includesBcc = includesBcc
      self.zoneOffsetMinutes = zoneOffsetMinutes
    }
  }

  /// How messages are written.
  public var options: Options

  /// Creates a writer.
  public init(options: Options = Options()) {
    self.options = options
  }

  /// Writes `message` to a new file at `url` (created owner-only; an existing file is an
  /// error, never overwritten), flushed to disk once this returns. The folder that holds it is
  /// flushed too, so that the file's name is there after a crash, but only as a best effort: a
  /// folder that cannot be opened or flushed is not an error. On any failure the file is
  /// removed.
  /// Message-ID and boundaries come from the system's random source.
  public func write(_ message: OutgoingMessage, toFile url: URL) throws -> WrittenMessage {
    var random = SystemRandomNumberGenerator()
    return try write(message, toFile: url, random: &random)
  }

  /// Writes `message` to a new file at `url`, as ``write(_:toFile:)``, with the Message-ID
  /// (unless given) and the boundary drawn from `random`.
  public func write(
    _ message: OutgoingMessage, toFile url: URL, random: inout some RandomNumberGenerator
  ) throws -> WrittenMessage {
    try write(message, toFile: url, random: &random, closing: FileSink.systemClose)
  }

  /// ``write(_:toFile:random:)`` closing the file with `closing`: tests make closing fail.
  func write(
    _ message: OutgoingMessage, toFile url: URL, random: inout some RandomNumberGenerator,
    closing: @escaping (Int32) -> Int32
  ) throws -> WrittenMessage {
    let prepared = try PreparedMessage(message, options: options, random: &random)
    var sink = try FileSink(creating: url, closing: closing)
    do {
      let result = try prepared.write(to: &sink)
      try sink.finish()
      FileSink.syncFolder(of: url)
      return result
    } catch {
      sink.abandon()
      throw error
    }
  }

  /// Writes `message` to `sink`, with the Message-ID (unless given) and the boundary drawn
  /// from `random`. Input errors are thrown before anything reaches the sink.
  public func write(
    _ message: OutgoingMessage, to sink: inout some MessageSink,
    random: inout some RandomNumberGenerator
  ) throws -> WrittenMessage {
    let prepared = try PreparedMessage(message, options: options, random: &random)
    return try prepared.write(to: &sink)
  }
}

/// Where a written message goes, a piece at a time.
public protocol MessageSink {
  /// Appends `bytes` (at most ``MessageWriter/chunkSize``) to what was written before.
  mutating func write(_ bytes: UnsafeRawBufferPointer) throws
}

/// A sink that keeps the message in memory.
public struct DataMessageSink: MessageSink, Sendable {
  /// The bytes written so far.
  public private(set) var data = Data()

  /// Creates an empty sink.
  public init() {}

  public mutating func write(_ bytes: UnsafeRawBufferPointer) throws {
    guard let base = bytes.baseAddress else { return }
    data.append(base.assumingMemoryBound(to: UInt8.self), count: bytes.count)
  }
}

/// What writing a message gave.
public struct WrittenMessage: Sendable, Hashable {
  /// The Message-ID written, with its angle brackets (as ``ReadableMessage/messageID`` gives
  /// it).
  public var messageID: String
  /// The size of the message in bytes.
  public var byteCount: Int64
  /// Whether sending it needs SMTPUTF8 (RFC 6531): an address (Bcc included, which goes in the
  /// envelope) or another header value is UTF-8. Such addresses are written as they are, never
  /// altered.
  public var needsSMTPUTF8: Bool
  /// Whether any byte of the message is outside ASCII: the header (see ``needsSMTPUTF8``) or
  /// text in 8bit.
  public var contains8BitBytes: Bool
  /// The transfer encoding of the text: 7bit, 8bit or quoted-printable.
  public var textTransferEncoding: TransferEncoding

  /// Creates a result: for stores and fakes that stand in for the writer.
  public init(
    messageID: String, byteCount: Int64, needsSMTPUTF8: Bool, contains8BitBytes: Bool,
    textTransferEncoding: TransferEncoding
  ) {
    self.messageID = messageID
    self.byteCount = byteCount
    self.needsSMTPUTF8 = needsSMTPUTF8
    self.contains8BitBytes = contains8BitBytes
    self.textTransferEncoding = textTransferEncoding
  }
}

/// Why a message could not be written.
public enum MessageWriterError: Error, Sendable, Hashable {
  /// A value of this header field (a name, an address, the subject, a message id, a file name,
  /// a media type) holds a CR or LF, which could add header fields.
  case lineBreakInHeader(field: String)
  /// An address of this field is not an addr-spec (`local@domain`).
  case invalidAddress(field: String, address: String)
  /// A message id of this field is malformed.
  case invalidMessageID(field: String, id: String)
  /// An attachment's media type is not `type/subtype`.
  case invalidMediaType(String)
  /// A text attachment's charset is not a charset name (an RFC 2045 token of at most 64 bytes).
  case invalidCharset(String)
  /// An attachment's media type cannot be sent in Base64 (a multipart, `message/rfc822`).
  case unsupportedAttachmentType(String)
  /// The date is not within the years 1 to 9999.
  case dateOutOfRange
  /// The zone offset is not within -1439 to 1439 minutes.
  case invalidZoneOffset(minutes: Int)
  /// A header field would hold a line over 998 bytes: an address or a message id too long.
  case headerTooLong(field: String)
  /// The attachment at this index (from 0) is not a regular file.
  case attachmentNotAFile(index: Int)
  /// Reading the attachment at this index (from 0) failed with this `errno`.
  case attachmentUnreadable(index: Int, code: Int32)
  /// Creating or writing the file failed with this `errno` (`EEXIST` when it exists).
  case fileNotWritten(code: Int32)
}

/// A message checked and laid out: everything but the attachments' content, which is read
/// while it is written.
struct PreparedMessage {
  /// The header of the message, with the blank line that ends it.
  var header: [UInt8]
  /// The text part's header, with its blank line, when the message is a multipart.
  var textHeader: [UInt8] = []
  /// The text, encoded, every line ending with CRLF.
  var text: [UInt8]
  var boundary: [UInt8] = []
  var attachments: [(header: [UInt8], source: OutgoingAttachment.Source)] = []
  var result: WrittenMessage

  init(
    _ message: OutgoingMessage, options: MessageWriter.Options,
    random: inout some RandomNumberGenerator
  ) throws {
    let from = try AddressSyntax.check(message.from, field: "From")
    let to = try message.to.map { try AddressSyntax.check($0, field: "To") }
    let cc = try message.cc.map { try AddressSyntax.check($0, field: "Cc") }
    let bcc = try message.bcc.map { try AddressSyntax.check($0, field: "Bcc") }
    if HeaderValue.hasLineBreak(message.subject) {
      throw MessageWriterError.lineBreakInHeader(field: "Subject")
    }
    let inReplyTo = try message.inReplyTo.map {
      try AddressSyntax.reference($0, field: "In-Reply-To")
    }
    let references = try message.references.map {
      try AddressSyntax.reference($0, field: "References")
    }
    let date = try DateText.text(message.date, zoneMinutes: options.zoneOffsetMinutes)
    let messageID =
      try message.messageID.map(AddressSyntax.ownMessageID)
      ?? Self.newMessageID(domain: from.domain, random: &random)

    // The text.
    let lines = FlowedWriter.lines(message.text)
    let encoding = Self.encoding(of: lines, preferring: options.textEncoding)
    var text: [UInt8] = []
    for line in lines {
      for encoded in encoding == .quotedPrintable ? QuotedPrintableWriter.encode(line) : [line] {
        text += encoded
        text += [ASCII.cr, ASCII.lf]
      }
    }
    self.text = text
    let textType = Array("text/plain; charset=utf-8; format=flowed; delsp=no".utf8)
    let encodingName: String =
      switch encoding {
      case .sevenBit: "7bit"
      case .eightBit: "8bit"
      default: "quoted-printable"
      }

    // The attachments.
    for attachment in message.attachments {
      attachments.append((try Self.attachmentHeader(attachment), attachment.source))
    }

    // The header.
    var fields: [[UInt8]] = []
    var field = HeaderFieldWriter("Date")
    field.append(Array(date.utf8))
    fields.append(try field.finished())
    field = HeaderFieldWriter("From")
    field.appendAddresses([from])
    fields.append(try field.finished())
    for (name, list) in [("To", to), ("Cc", cc), ("Bcc", options.includesBcc ? bcc : [])]
    where !list.isEmpty {
      field = HeaderFieldWriter(name)
      field.appendAddresses(list)
      fields.append(try field.finished())
    }
    field = HeaderFieldWriter("Subject")
    field.appendText(HeaderValue.trimmed(message.subject))
    fields.append(try field.finished())
    field = HeaderFieldWriter("Message-ID")
    field.append(messageID)
    fields.append(try field.finished())
    for (name, ids) in [("In-Reply-To", inReplyTo), ("References", references)]
    where !ids.isEmpty {
      field = HeaderFieldWriter(name)
      for id in ids { field.append(id) }
      fields.append(try field.finished())
    }
    fields.append(Array("MIME-Version: 1.0\r\n".utf8))
    if attachments.isEmpty {
      fields.append(Array("Content-Type: ".utf8) + textType + [ASCII.cr, ASCII.lf])
      fields.append(Array("Content-Transfer-Encoding: \(encodingName)\r\n".utf8))
    } else {
      boundary = Self.newBoundary(notIn: text, random: &random)
      fields.append(
        Array("Content-Type: multipart/mixed;\r\n boundary=\"".utf8) + boundary
          + Array("\"\r\n".utf8))
      // A multipart's encoding says what its parts hold (RFC 2045 6.4).
      if encoding == .eightBit { fields.append(Array("Content-Transfer-Encoding: 8bit\r\n".utf8)) }
      textHeader =
        Array("Content-Type: ".utf8) + textType
        + Array("\r\nContent-Transfer-Encoding: \(encodingName)\r\n\r\n".utf8)
    }
    header = Array(fields.joined()) + [ASCII.cr, ASCII.lf]

    let headerIs8Bit = header.contains { $0 >= 0x80 }
    result = WrittenMessage(
      messageID: String(decoding: messageID, as: UTF8.self), byteCount: 0,
      needsSMTPUTF8: headerIs8Bit || bcc.contains(where: \.needsUTF8),
      contains8BitBytes: headerIs8Bit || (encoding == .eightBit && text.contains { $0 >= 0x80 }),
      textTransferEncoding: encoding)
  }

  /// 7bit when every line is ASCII without NUL and at most 998 bytes; else 8bit when
  /// `preferred` allows it and no line is longer or holds a NUL; else quoted-printable.
  static func encoding(of lines: [[UInt8]], preferring preferred: MessageWriter.TextEncoding)
    -> TransferEncoding
  {
    var ascii = true
    for line in lines {
      if line.count > HeaderFieldWriter.maximumLength || line.contains(0) {
        return .quotedPrintable
      }
      if ascii, line.contains(where: { $0 >= 0x80 }) { ascii = false }
    }
    if ascii { return .sevenBit }
    return preferred == .eightBit ? .eightBit : .quotedPrintable
  }

  /// `<128 random bits in hexadecimal@domain>`.
  static func newMessageID(domain: String, random: inout some RandomNumberGenerator) -> [UInt8] {
    Array(("<" + hex(random.next()) + hex(random.next()) + "@" + domain + ">").utf8)
  }

  /// `=_` and 128 random bits in hexadecimal: 34 characters of RFC 2046's bchars. Base64 has
  /// no `-`, and quoted-printable never has `=_`, so neither can hold a line starting with
  /// `--` and the boundary; the text in 7bit or 8bit can, by a chance of 2^-128, and is
  /// checked: a boundary it holds is drawn again. The headers of the parts start every line
  /// with a field name or a space.
  static func newBoundary(notIn text: [UInt8], random: inout some RandomNumberGenerator)
    -> [UInt8]
  {
    while true {
      let boundary = Array(("=_" + hex(random.next()) + hex(random.next())).utf8)
      if !containsDelimiter(text, boundary) { return boundary }
    }
  }

  /// Whether a line of `text` starts with `--` and `boundary`.
  static func containsDelimiter(_ text: [UInt8], _ boundary: [UInt8]) -> Bool {
    let delimiter = [ASCII.dash, ASCII.dash] + boundary
    var lineStart = 0
    while lineStart < text.count {
      if text[lineStart...].starts(with: delimiter) { return true }
      guard let lf = text[lineStart...].firstIndex(of: ASCII.lf) else { return false }
      lineStart = lf + 1
    }
    return false
  }

  private static func hex(_ value: UInt64) -> String {
    let digits = String(value, radix: 16)
    return String(repeating: "0", count: 16 - digits.count) + digits
  }

  /// An attachment's Content-Type (with the charset of a text attachment), Content-Disposition
  /// and Content-Transfer-Encoding, and the blank line after them.
  static func attachmentHeader(_ attachment: OutgoingAttachment) throws -> [UInt8] {
    let type = try MediaParameters.checkedMediaType(attachment.mediaType)
    var charset: String?
    if type.hasPrefix("text/"), let given = attachment.charset {
      guard let checked = MediaParameters.charsetName(given) else {
        throw MessageWriterError.invalidCharset(given)
      }
      charset = checked
    }
    if HeaderValue.hasLineBreak(attachment.fileName) {
      throw MessageWriterError.lineBreakInHeader(field: "Content-Disposition")
    }
    let name = HeaderValue.trimmed(attachment.fileName)
    var contentType = HeaderFieldWriter("Content-Type")
    var disposition = HeaderFieldWriter("Content-Disposition")
    var typeWords = [Array(type.utf8)]
    if let charset { typeWords.append(Array("charset=\(charset)".utf8)) }
    for (index, word) in typeWords.enumerated() {
      let last = index == typeWords.count - 1 && name.isEmpty
      contentType.append(last ? word : word + [ASCII.semicolon])
    }
    if name.isEmpty {
      disposition.append(Array("attachment".utf8))
    } else {
      MediaParameters.appendName(name, to: &contentType)
      disposition.append(Array("attachment;".utf8))
      try MediaParameters.appendFileName(name, to: &disposition)
    }
    return try contentType.finished() + disposition.finished()
      + Array("Content-Transfer-Encoding: base64\r\n\r\n".utf8)
  }

  /// Writes the message to `sink`.
  func write(to sink: inout some MessageSink) throws -> WrittenMessage {
    var measure = WriteMeasure()
    return try write(to: &sink, measure: &measure)
  }

  /// Writes the message to `sink`, recording in `measure` how attachments were read and
  /// encoded.
  func write(to sink: inout some MessageSink, measure: inout WriteMeasure) throws
    -> WrittenMessage
  {
    var output = MessageOutput(sink: sink)
    defer { sink = output.sink }
    try output.append(header)
    if boundary.isEmpty {
      try output.append(text)
    } else {
      let delimiter = [ASCII.dash, ASCII.dash] + boundary
      try output.append(delimiter + [ASCII.cr, ASCII.lf])
      try output.append(textHeader)
      try output.append(text)
      for (index, attachment) in attachments.enumerated() {
        try output.append([ASCII.cr, ASCII.lf] + delimiter + [ASCII.cr, ASCII.lf])
        try output.append(attachment.header)
        try Self.writeBase64(
          attachment.source, index: index, to: &output, measure: &measure)
      }
      try output.append(
        [ASCII.cr, ASCII.lf] + delimiter + [ASCII.dash, ASCII.dash, ASCII.cr, ASCII.lf])
    }
    try output.flush()
    var result = result
    result.byteCount = output.byteCount
    return result
  }

  /// An attachment's content in Base64, read a piece at a time.
  private static func writeBase64(
    _ source: OutgoingAttachment.Source, index: Int,
    to output: inout MessageOutput<some MessageSink>, measure: inout WriteMeasure
  ) throws {
    var encoded = [UInt8](repeating: 0, count: Base64Writer.encodedPieceLength)
    var first = true
    // The attachment's bytes read from its file, and its bytes written out (encoded and handed
    // to the output), counted where each happens: their difference is what is held ahead.
    var bytesRead = 0
    var bytesWritten = 0
    func emit(_ piece: UnsafeRawBufferPointer) throws {
      measure.largestPiece = max(measure.largestPiece, piece.count)
      let count = encoded.withUnsafeMutableBytes {
        Base64Writer.encode(piece, first: first, into: $0)
      }
      measure.largestEncodeBuffer = max(measure.largestEncodeBuffer, encoded.count)
      first = false
      try encoded.withUnsafeBytes {
        try output.append(UnsafeRawBufferPointer(rebasing: $0[0..<count]))
      }
      bytesWritten += piece.count
    }
    switch source {
    case .data(let data):
      try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
          let end = min(offset + Base64Writer.bytesPerPiece, bytes.count)
          try emit(UnsafeRawBufferPointer(rebasing: bytes[offset..<end]))
          offset = end
        }
      }
    case .file(let url):
      let file = try AttachmentFile(url, index: index)
      defer { file.close() }
      var piece = [UInt8](repeating: 0, count: Base64Writer.bytesPerPiece)
      while true {
        let count = try piece.withUnsafeMutableBytes { try file.fill($0) }
        measure.largestFileRead = max(measure.largestFileRead, count)
        measure.fileBytesRead += Int64(count)
        bytesRead += count
        measure.largestReadAhead = max(measure.largestReadAhead, bytesRead - bytesWritten)
        if count == 0 { break }
        try piece.withUnsafeBytes { try emit(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
        if count < piece.count { break }
      }
    }
  }
}

/// How a message's attachments were read and encoded: what tests assert to show that an
/// attachment is never held whole in memory.
struct WriteMeasure {
  /// The most bytes one read from an attachment's file gave (one fill of the read buffer,
  /// which may take several reads of the system).
  var largestFileRead = 0
  /// The most bytes read from an attachment's file and not written out yet (encoded and
  /// handed to the output), just after each read: what the writer holds ahead of its output.
  /// Counted where the bytes are read and where they are written out, so a writer that read
  /// the whole file before writing it out would show the whole file here.
  var largestReadAhead = 0
  /// The bytes read from attachments' files in all.
  var fileBytesRead: Int64 = 0
  /// The most bytes encoded at once.
  var largestPiece = 0
  /// The largest buffer the Base64 was encoded into.
  var largestEncodeBuffer = 0
}

/// The writer's output: a buffer of ``MessageWriter/chunkSize`` bytes in front of the sink.
struct MessageOutput<Sink: MessageSink> {
  var sink: Sink
  private var buffer: [UInt8] = []
  /// The bytes given so far.
  private(set) var byteCount: Int64 = 0

  init(sink: Sink) {
    self.sink = sink
    buffer.reserveCapacity(MessageWriter.chunkSize)
  }

  mutating func append(_ bytes: [UInt8]) throws {
    try bytes.withUnsafeBytes { try append($0) }
  }

  /// Appends `bytes`, handing the sink a full buffer whenever one fills.
  mutating func append(_ bytes: UnsafeRawBufferPointer) throws {
    var offset = 0
    while offset < bytes.count {
      let count = min(bytes.count - offset, MessageWriter.chunkSize - buffer.count)
      buffer.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + count]))
      offset += count
      if buffer.count == MessageWriter.chunkSize { try flush() }
    }
    byteCount += Int64(bytes.count)
  }

  mutating func flush() throws {
    guard !buffer.isEmpty else { return }
    try buffer.withUnsafeBytes { try sink.write($0) }
    buffer.removeAll(keepingCapacity: true)
  }
}

/// An attachment's file, open for reading.
private struct AttachmentFile {
  let descriptor: Int32
  let index: Int

  init(_ url: URL, index: Int) throws {
    self.index = index
    let (descriptor, code) = url.withUnsafeFileSystemRepresentation { path -> (Int32, Int32) in
      guard let path else { return (-1, EINVAL) }
      let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
      return (descriptor, descriptor < 0 ? errno : 0)
    }
    guard descriptor >= 0 else {
      throw MessageWriterError.attachmentUnreadable(index: index, code: code)
    }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
      let code = errno
      _ = Glue.close(descriptor)
      throw MessageWriterError.attachmentUnreadable(index: index, code: code)
    }
    guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
      _ = Glue.close(descriptor)
      throw MessageWriterError.attachmentNotAFile(index: index)
    }
    self.descriptor = descriptor
  }

  /// Reads until `buffer` is full or the file ends; returns the bytes read.
  func fill(_ buffer: UnsafeMutableRawBufferPointer) throws -> Int {
    guard let base = buffer.baseAddress else { return 0 }
    var count = 0
    while count < buffer.count {
      let read = Glue.read(descriptor, base + count, buffer.count - count)
      if read < 0 {
        let code = errno
        if code == EINTR { continue }
        throw MessageWriterError.attachmentUnreadable(index: index, code: code)
      }
      if read == 0 { break }
      count += read
    }
    return count
  }

  func close() {
    _ = Glue.close(descriptor)
  }
}

/// A new file the message is written to.
struct FileSink: MessageSink {
  let url: URL
  /// The open file; -1 once closed.
  private var descriptor: Int32
  private let closing: (Int32) -> Int32

  /// The system's `close`.
  static let systemClose: @Sendable (Int32) -> Int32 = { Glue.close($0) }

  init(creating url: URL, closing: @escaping (Int32) -> Int32) throws {
    self.url = url
    self.closing = closing
    let (descriptor, code) = url.withUnsafeFileSystemRepresentation { path -> (Int32, Int32) in
      guard let path else { return (-1, EINVAL) }
      let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      return (descriptor, descriptor < 0 ? errno : 0)
    }
    guard descriptor >= 0 else { throw MessageWriterError.fileNotWritten(code: code) }
    self.descriptor = descriptor
  }

  mutating func write(_ bytes: UnsafeRawBufferPointer) throws {
    guard let base = bytes.baseAddress else { return }
    var offset = 0
    while offset < bytes.count {
      let written = Glue.write(descriptor, base + offset, bytes.count - offset)
      if written < 0 {
        let code = errno
        if code == EINTR { continue }
        throw MessageWriterError.fileNotWritten(code: code)
      }
      offset += written
    }
  }

  /// Flushes the file to disk and closes it. When closing fails (a write the file system
  /// reports only then), the file is removed, compared through a duplicate descriptor that
  /// keeps it open meanwhile, and the failure thrown. On other failures the file stays open
  /// for ``abandon()``.
  mutating func finish() throws {
    guard fsync(descriptor) == 0 else { throw MessageWriterError.fileNotWritten(code: errno) }
    let keeper = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
    guard keeper >= 0 else { throw MessageWriterError.fileNotWritten(code: errno) }
    let closed = descriptor
    descriptor = -1
    if closing(closed) == 0 {
      _ = Glue.close(keeper)
      return
    }
    let code = errno
    Self.removeIfOpen(url, keeper)
    _ = Glue.close(keeper)
    throw MessageWriterError.fileNotWritten(code: code)
  }

  /// Removes the file and closes it, unless ``finish()`` closed it.
  mutating func abandon() {
    guard descriptor >= 0 else { return }
    Self.removeIfOpen(url, descriptor)
    _ = closing(descriptor)
    descriptor = -1
  }

  /// Flushes the folder holding `url`, so that its new name is on the disk too; best effort.
  static func syncFolder(of url: URL) {
    url.deletingLastPathComponent().withUnsafeFileSystemRepresentation { path in
      guard let path else { return }
      let descriptor = open(path, O_RDONLY | O_CLOEXEC)
      guard descriptor >= 0 else { return }
      _ = fsync(descriptor)
      _ = Glue.close(descriptor)
    }
  }

  /// Removes the file at `url` only while it is still the one open as `descriptor`, which the
  /// caller keeps open until this returns.
  private static func removeIfOpen(_ url: URL, _ descriptor: Int32) {
    var created = stat()
    guard fstat(descriptor, &created) == 0 else { return }
    url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return }
      var current = stat()
      guard lstat(path, &current) == 0, current.st_dev == created.st_dev,
        current.st_ino == created.st_ino
      else { return }
      _ = unlink(path)
    }
  }
}

/// The system calls whose names the types above also use.
private enum Glue {
  static func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
      Darwin.read(descriptor, buffer, count)
    #elseif canImport(Glibc)
      Glibc.read(descriptor, buffer, count)
    #else
      Musl.read(descriptor, buffer, count)
    #endif
  }

  static func write(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
      Darwin.write(descriptor, buffer, count)
    #elseif canImport(Glibc)
      Glibc.write(descriptor, buffer, count)
    #else
      Musl.write(descriptor, buffer, count)
    #endif
  }

  static func close(_ descriptor: Int32) -> Int32 {
    #if canImport(Darwin)
      Darwin.close(descriptor)
    #elseif canImport(Glibc)
      Glibc.close(descriptor)
    #else
      Musl.close(descriptor)
    #endif
  }
}
