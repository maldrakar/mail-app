import Foundation
import MailModel

/// A message to send, as the user composed it: what ``MessageWriter`` writes as an RFC 5322
/// message with MIME.
///
/// Addresses, the subject, message ids and file names are given as text; the writer checks
/// them and encodes them for the header. Nothing here names the app, its version, the device
/// or the host.
public struct OutgoingMessage: Sendable {
  /// The author. Its domain also names the generated Message-ID.
  public var from: EmailAddress
  /// The To recipients.
  public var to: [EmailAddress]
  /// The Cc recipients.
  public var cc: [EmailAddress]
  /// The Bcc recipients: written only when ``MessageWriter/Options/includesBcc`` is set (the
  /// copy filed in Sent), never in the message sent.
  public var bcc: [EmailAddress]
  /// The subject, plain text (white space at either end is not written).
  public var subject: String
  /// When the message was sent, written in the writer's zone
  /// (``MessageWriter/Options/zoneOffsetMinutes``).
  public var date: Date
  /// The Message-ID, `left@right` with or without angle brackets; `nil` to have the writer
  /// make one (``WrittenMessage/messageID`` gives it back).
  public var messageID: String?
  /// The message ids this message replies to (In-Reply-To), with or without angle brackets.
  public var inReplyTo: [String]
  /// The message ids of the thread (References), oldest first, with or without angle brackets.
  public var references: [String]
  /// The text, with any line breaks (CRLF, LF or CR), in the reader's flowed model: quoted
  /// lines start with one `>` per level followed by a space, as ``ReadableMessage/plainText``
  /// gives them.
  ///
  /// A line's leading run of `>` is always its quote level, so an unquoted line cannot start
  /// with `>`: `>x` is written as `x` quoted once, and reads back as `> x`.
  public var text: String
  /// The attachments, in order, after the text.
  public var attachments: [OutgoingAttachment]

  /// Creates a message.
  public init(
    from: EmailAddress, to: [EmailAddress] = [], cc: [EmailAddress] = [],
    bcc: [EmailAddress] = [], subject: String = "", date: Date, messageID: String? = nil,
    inReplyTo: [String] = [], references: [String] = [], text: String = "",
    attachments: [OutgoingAttachment] = []
  ) {
    self.from = from
    self.to = to
    self.cc = cc
    self.bcc = bcc
    self.subject = subject
    self.date = date
    self.messageID = messageID
    self.inReplyTo = inReplyTo
    self.references = references
    self.text = text
    self.attachments = attachments
  }
}

/// A file attached to an ``OutgoingMessage``.
public struct OutgoingAttachment: Sendable {
  /// Where the attachment's bytes come from.
  public enum Source: Sendable {
    /// A regular file, read in pieces while the message is written.
    case file(URL)
    /// Bytes in memory.
    case data(Data)
  }

  /// The bytes.
  public var source: Source
  /// The name the recipient sees; empty for none.
  public var fileName: String
  /// The media type, `type/subtype` (``MediaTypes`` gives one for a file name).
  public var mediaType: String
  /// The charset of a text attachment (`text/*`), written as the `charset` parameter of its
  /// Content-Type so that the recipient reads its bytes as they were meant (`windows-1251`,
  /// say); `nil` for none. A charset name (an RFC 2045 token of at most 64 bytes, as every name
  /// IANA registers is), or the writer refuses it; not written for any other media type.
  public var charset: String?

  /// Creates an attachment.
  public init(source: Source, fileName: String, mediaType: String, charset: String? = nil) {
    self.source = source
    self.fileName = fileName
    self.mediaType = mediaType
    self.charset = charset
  }

  /// An attachment of the file at `url`, named after the file unless `fileName` is given, its
  /// media type from the name's extension unless `mediaType` is given.
  public init(
    file url: URL, fileName: String? = nil, mediaType: String? = nil, charset: String? = nil
  ) {
    let name = fileName ?? url.lastPathComponent
    self.init(
      source: .file(url), fileName: name,
      mediaType: mediaType ?? MediaTypes.type(forFileName: name), charset: charset)
  }
}

/// Media types for common file extensions, the same on every platform. A saved message (`.eml`)
/// is not in the table: an attachment is written in Base64, which RFC 2046 does not allow for
/// `message/rfc822`, so it goes as ``fallback``.
public enum MediaTypes {
  /// The type of anything not in the table.
  public static let fallback = "application/octet-stream"

  /// The media type for a file name's extension (in any case), else ``fallback``.
  public static func type(forFileName name: String) -> String {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return fallback }
    return type(forExtension: String(name[name.index(after: dot)...]))
  }

  /// The media type for an extension without its dot (in any case), else ``fallback``.
  public static func type(forExtension fileExtension: String) -> String {
    table[fileExtension.lowercased()] ?? fallback
  }

  private static let table: [String: String] = [
    "7z": "application/x-7z-compressed",
    "aac": "audio/aac",
    "avi": "video/x-msvideo",
    "bmp": "image/bmp",
    "csv": "text/csv",
    "doc": "application/msword",
    "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "epub": "application/epub+zip",
    "gif": "image/gif",
    "gz": "application/gzip",
    "heic": "image/heic",
    "heif": "image/heif",
    "htm": "text/html",
    "html": "text/html",
    "ics": "text/calendar",
    "jpeg": "image/jpeg",
    "jpg": "image/jpeg",
    "json": "application/json",
    "key": "application/vnd.apple.keynote",
    "m4a": "audio/mp4",
    "md": "text/markdown",
    "mov": "video/quicktime",
    "mp3": "audio/mpeg",
    "mp4": "video/mp4",
    "numbers": "application/vnd.apple.numbers",
    "odp": "application/vnd.oasis.opendocument.presentation",
    "ods": "application/vnd.oasis.opendocument.spreadsheet",
    "odt": "application/vnd.oasis.opendocument.text",
    "ogg": "audio/ogg",
    "pages": "application/vnd.apple.pages",
    "pdf": "application/pdf",
    "png": "image/png",
    "ppt": "application/vnd.ms-powerpoint",
    "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    "rtf": "application/rtf",
    "svg": "image/svg+xml",
    "tar": "application/x-tar",
    "tif": "image/tiff",
    "tiff": "image/tiff",
    "txt": "text/plain",
    "vcf": "text/vcard",
    "wav": "audio/wav",
    "webm": "video/webm",
    "webp": "image/webp",
    "xls": "application/vnd.ms-excel",
    "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "xml": "application/xml",
    "zip": "application/zip",
  ]
}
