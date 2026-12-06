import Foundation
import MailContent
import MailEngine
import MailModel
import MailStore
import MailSync

/// A message read for the reading view: its headers as text for native views, the document its
/// web view shows, what the remote-image opt-in needs (0009), and its attachments.
///
/// Everything the sender wrote and the reading view shows outside the web view (names,
/// addresses, subject, attachment names) is stripped of control and format characters
/// (``displayText(_:)``), so that it cannot reorder or hide text around it.
public struct ReadingMessage: Sendable, Identifiable {
  /// What 0009 requires the view to say before remote images are loaded: no proxy can hide
  /// the reader, because the app has no server of its own.
  public static let remoteImagesWarning =
    "Loading remote images tells the sender that you opened this message and reveals your IP "
    + "address, which can show roughly where you are. Mail apps with a server of their own can "
    + "load images through it; this app has none, so the images come straight from the "
    + "sender's servers."

  /// The message.
  public let id: MessageID
  /// The account the message belongs to (0011).
  public let accountID: AccountID
  /// The subject, or "(no subject)".
  public let subject: String
  /// The From addresses, as text ("Name <address>").
  public let from: [String]
  /// The To addresses, as text.
  public let to: [String]
  /// The Cc addresses, as text.
  public let cc: [String]
  /// The date the message says it was written, else the date it was received.
  public let date: Date
  /// The document the web view shows: the sanitised HTML, or the plain text made into HTML,
  /// each with ``ReadingDocument``'s head; `nil` when the message has no body to show.
  public let document: String?
  /// Whether the body is HTML (else plain text, or none).
  public let isHTML: Bool
  /// Whether remote images are kept in ``document`` (and so the web view lets them load).
  public let remoteImagesLoaded: Bool
  /// How many remote images were removed because remote images are off.
  public let blockedRemoteImages: Int
  /// The sender the opt-in applies to (the engine's normalised address); `nil` when the message
  /// has no single From address, which cannot be opted in.
  public let sender: SenderAddress?
  /// Whether the user allows remote images from ``sender``.
  public let senderAllowsRemoteImages: Bool
  /// The attachments, in the order of the message.
  public let attachments: [AttachmentItem]
  /// What could not be read in full, as text; empty for a message read whole.
  public let problems: [String]

  /// The opened message, for inline parts and attachments.
  let opened: OpenedMessage

  init(_ opened: OpenedMessage) {
    self.opened = opened
    let content = opened.content
    let header = opened.message.header
    id = opened.id
    accountID = opened.accountID
    let subject = Self.bounded(Self.displayText(content.subject ?? header.subject ?? ""))
    self.subject = subject.isEmpty ? "(no subject)" : subject
    from = Self.addresses(content.from.isEmpty ? header.from : content.from)
    to = Self.addresses(content.to)
    cc = Self.addresses(content.cc)
    date = content.date ?? header.receivedDate
    sender = opened.sender
    senderAllowsRemoteImages = opened.senderAllowsRemoteImages
    remoteImagesLoaded = opened.remoteImages == .allowed
    var problems: [String] =
      content.problems.isEmpty ? [] : ["Parts of the message could not be read."]
    switch opened.display {
    case .html(let sanitized):
      document = ReadingDocument.html(sanitized.html, remoteImages: remoteImagesLoaded)
      isHTML = true
      blockedRemoteImages = sanitized.blockedRemoteImages
      if !sanitized.problems.isEmpty {
        problems.append("The message was simplified to show it safely.")
      }
    case .plain(let text):
      if let shortened = ReadingDocument.truncated(text, toBytes: ReadingDocument.plainTextLimit) {
        document = ReadingDocument.plain(shortened)
        problems.append(
          "The message's text is longer than 10 MB; only its first 10 MB are shown.")
      } else {
        document = ReadingDocument.plain(text)
      }
      isHTML = false
      blockedRemoteImages = 0
    case .empty:
      document = nil
      isHTML = false
      blockedRemoteImages = 0
    }
    self.problems = problems
    attachments = opened.attachments.enumerated().map { AttachmentItem(index: $0, part: $1) }
  }

  /// Whether remote images were removed, so that the view says so and offers to load them.
  public var imagesBlocked: Bool { !remoteImagesLoaded && blockedRemoteImages > 0 }

  /// Whether the view offers to load this sender's images always: images were blocked and the
  /// message has a single sender.
  public var offersSenderOptIn: Bool { imagesBlocked && sender != nil }

  /// Whether the view offers to stop loading this sender's images: the sender is opted in.
  public var offersSenderOptOut: Bool { sender != nil && senderAllowsRemoteImages }

  /// The inline part a `cid:` address names, for the web view, which passes the address as
  /// written: the lookup (``MailContent/ReadableMessage/part(contentID:)``) takes the scheme off
  /// and percent-decodes once, as it does when it tells the inline images from the
  /// attachments. `nil` when the message has none by that name.
  public func inlinePart(contentID: String) -> MessagePart? {
    opened.content.part(contentID: contentID)
  }

  /// An address as one line of text: "Name <address>", or the address alone.
  static func describe(_ address: EmailAddress) -> String {
    let name = bounded(displayText(address.name ?? ""), to: 200)
    let mail = bounded(displayText(address.address), to: 400)
    if name.isEmpty || name == mail { return mail }
    return "\(name) <\(mail)>"
  }

  /// The most addresses listed in one field; the rest are counted ("and 12 more").
  static let maximumAddresses = 50

  /// `addresses` as text, at most ``maximumAddresses`` of them and a count of the rest.
  static func addresses(_ addresses: [EmailAddress]) -> [String] {
    var listed = addresses.prefix(maximumAddresses).map(describe)
    if addresses.count > maximumAddresses {
      listed.append("and \(addresses.count - maximumAddresses) more")
    }
    return listed
  }

  /// `text` cut to `limit` characters, with "…" when it was longer: what the sender wrote in a
  /// header can be far longer than anything a reader reads in one line.
  static func bounded(_ text: String, to limit: Int = 1_000) -> String {
    guard text.count > limit else { return text }
    return String(text.prefix(limit)) + "…"
  }

  /// `text` as one line safe to show next to other text: control characters, Unicode format
  /// characters (bidirectional controls, zero-width characters) and line or paragraph
  /// separators become spaces, runs of white space one space, without white space at its ends.
  public static func displayText(_ text: String) -> String {
    cleaned(text, beyond: nil)
  }

  /// ``bounded(_:to:)`` of ``displayText(_:)``: the same line, read only as far as it shows.
  /// A list row asks for it each time it is drawn, and a header can be a megabyte long; this
  /// costs what the row shows, not the whole header (only a header made mostly of what
  /// ``displayText(_:)`` hides is read further).
  static func displayLine(_ text: String, limit: Int = 1_000) -> String {
    bounded(cleaned(text, beyond: limit), to: limit)
  }

  /// ``displayText(_:)``; with `limit`, only its start once that holds more than `limit`
  /// characters. Those characters are the whole text's first ones: the cleaned start of `text`
  /// is the start of the cleaned whole, and where a character ends depends only on what comes
  /// before the next one, which the start holds.
  private static func cleaned(_ text: String, beyond limit: Int?) -> String {
    var output = String.UnicodeScalarView()
    var pendingSpace = false
    var appended = 0
    var nextCheck = limit.map { $0 + 1 }
    for scalar in text.unicodeScalars {
      let hidden: Bool
      switch scalar.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse,
        .unassigned:
        hidden = true
      default:
        hidden = scalar.properties.isWhitespace
      }
      if hidden {
        pendingSpace = !output.isEmpty
        continue
      }
      if pendingSpace {
        output.append(" ")
        appended += 1
      }
      pendingSpace = false
      output.append(scalar)
      appended += 1
      // Characters are counted at doubling sizes only, so counting costs as much as cleaning.
      if let limit, let check = nextCheck, appended >= check {
        let shown = String(output)
        if shown.count > limit { return shown }
        nextCheck = appended * 2
      }
    }
    return String(output)
  }
}

/// An attachment as the reading view lists it.
public struct AttachmentItem: Sendable, Identifiable {
  /// Its position among the message's attachments.
  public let id: Int
  /// A name safe to show and to use as a file name
  /// (``AttachmentNames/safeFileName(_:index:mediaType:)``).
  public let name: String
  /// The media type in lower case.
  public let mediaType: String
  /// The decoded size, estimated, in bytes.
  public let size: Int
  /// Whether the app opens it in the default app: never for a type that runs programs or
  /// installs something (``AttachmentNames/runsOrInstalls(_:)``); it can still be saved.
  public let opensInDefaultApp: Bool
  /// The part.
  let part: MessagePart

  init(index: Int, part: MessagePart) {
    id = index
    self.part = part
    name = AttachmentNames.safeFileName(part.fileName, index: index + 1, mediaType: part.mediaType)
    mediaType = part.mediaType
    size = part.estimatedSize
    opensInDefaultApp = !AttachmentNames.runsOrInstalls(name)
  }
}

/// Why a message could not be read.
public struct ReadingFailure: Error, Hashable, Sendable {
  /// What kind of failure it is.
  public enum Kind: Hashable, Sendable {
    /// The body is not on this Mac and the server cannot be reached now.
    case notAvailableOffline
    /// The account needs the user (a rejected password, an untrusted certificate).
    case needsAttention
    /// The message is no longer stored, or no longer on the server.
    case notFound
    /// The store could not be used.
    case storage
    /// Anything else.
    case failed
  }

  /// What kind of failure it is.
  public let kind: Kind
  /// What to show people.
  public let message: String

  init(_ kind: Kind, _ message: String) {
    self.kind = kind
    self.message = message
  }

  init(_ error: any Error) {
    switch error {
    case let error as BodyFetchError:
      switch error.kind {
      case .notAvailableOffline:
        self.init(
          .notAvailableOffline,
          "This message is not on this Mac yet, and its server cannot be reached now. Try again "
            + "once the connection is back.")
      case .needsAttention:
        self.init(
          .needsAttention,
          "This message is not on this Mac yet, and its account needs attention before it can "
            + "be downloaded (see the account in the sidebar).")
      case .messageNotFound:
        self.init(.notFound, "This message is no longer on the server.")
      case .outOfSpace:
        self.init(.storage, "This message cannot be downloaded: the disk is full.")
      case .storageFailed, .notConfigured, .accountUnknown:
        self.init(.storage, "This message could not be stored or read on this Mac (\(error)).")
      case .failed:
        self.init(.failed, "This message could not be downloaded (\(error)).")
      }
    case let error as BodyReadError:
      self.init(.storage, "The stored message could not be read (\(error)).")
    default:
      self.init(
        .storage, "This message could not be read. \(AddAccountFailure(storing: error).message)")
    }
  }
}

/// The documents the reading view's web view shows: the sanitised HTML or the plain text, each
/// with a head of the app's own placed first, before anything from the message.
///
/// The head adds, as further layers behind the sanitiser (0021) and the web view's content
/// rules (0009): a content security policy that lets only `cid:` and `data:` images load (and
/// `http:` and `https:` images when remote images are allowed for the message), inline styles
/// and nothing else, and no DNS prefetching.
public enum ReadingDocument {
  /// The content security policy for a message with remote images allowed or not.
  public static func contentSecurityPolicy(remoteImages: Bool) -> String {
    "default-src 'none'; img-src cid: data:\(remoteImages ? " http: https:" : ""); "
      + "style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'"
  }

  /// The elements placed first in the document's head.
  public static func head(remoteImages: Bool) -> String {
    "<meta charset=\"utf-8\">"
      + "<meta http-equiv=\"Content-Security-Policy\" content=\""
      + contentSecurityPolicy(remoteImages: remoteImages) + "\">"
      + "<meta http-equiv=\"x-dns-prefetch-control\" content=\"off\">"
  }

  /// The sanitiser's document (which starts with `<html><head>`) with ``head(remoteImages:)``
  /// first in its head.
  public static func html(_ sanitized: String, remoteImages: Bool) -> String {
    let head = head(remoteImages: remoteImages)
    // The sanitiser's output is a serialised document: its first `<head>` is the head (the
    // message's text and attribute values are escaped, so `<` never starts anything else).
    guard let range = sanitized.range(of: "<head>") else {
      return "<html><head>\(head)</head><body>\(sanitized)</body></html>"
    }
    return sanitized.replacingCharacters(in: range, with: "<head>\(head)")
  }

  /// The most plain text shown, in bytes of UTF-8: the same bound the sanitiser puts on HTML.
  /// Without it a body of any size would be escaped (up to six times its size) on the way to
  /// the web view, which keeps all it lays out in memory.
  public static let plainTextLimit = 10_000_000

  /// `text` cut to at most `limit` bytes of UTF-8, between two Unicode scalars (no scalar is
  /// split); `nil` when it is no longer than that.
  public static func truncated(_ text: String, toBytes limit: Int) -> String? {
    guard text.utf8.count > limit else { return nil }
    var end = text.utf8.index(text.utf8.startIndex, offsetBy: limit)
    // Back to the start of the scalar the cut falls in: at most three bytes.
    while end > text.startIndex, end.samePosition(in: text.unicodeScalars) == nil {
      end = text.utf8.index(before: end)
    }
    return String(text[..<end])
  }

  /// A document showing `text` as it is, its line breaks kept, in the system's colours.
  public static func plain(_ text: String) -> String {
    "<html><head>\(head(remoteImages: false))"
      + "<style>:root{color-scheme:light dark}body{margin:12px 16px;"
      + "font:13px -apple-system,sans-serif;white-space:pre-wrap;overflow-wrap:anywhere}</style>"
      + "</head><body>\(escape(text))</body></html>"
  }

  /// `text` with the characters that HTML gives a meaning written as references.
  public static func escape(_ text: String) -> String {
    var output = ""
    output.reserveCapacity(text.utf8.count)
    for character in text.unicodeScalars {
      switch character {
      case "&": output += "&amp;"
      case "<": output += "&lt;"
      case ">": output += "&gt;"
      case "\"": output += "&quot;"
      case "'": output += "&#39;"
      case "\u{0}": output += "\u{FFFD}"
      default: output.unicodeScalars.append(character)
      }
    }
    return output
  }
}
