import Foundation
import MailContent
import MailModel
import NIOIMAP

/// Collects the parts of one FETCH response (they arrive as separate events) and maps them to
/// the store's types.
struct FetchAssembly {
  var uid: UInt32?
  var flags: [Flag]?
  var envelope: Envelope?
  var internalDate: ServerMessageDate?
  var size: Int?
  var modSequence: UInt64?
  /// The parsed BODYSTRUCTURE; `nil` when none arrived or the server's could not be parsed.
  var bodyStructure: BodyStructure?
  /// Whether a BODYSTRUCTURE arrived, parsable or not. The parser skips one it cannot read and
  /// reports it as invalid; the message then has no structure but is not incomplete.
  var bodyStructureArrived = false
  /// The streamed `BODY[HEADER.FIELDS (REFERENCES)]` bytes, if that section arrived.
  var referencesField: [UInt8]?
  /// Whether a streamed section is open, and which kind.
  var streaming: StreamingKind?

  /// Adds one attribute.
  mutating func add(_ attribute: MessageAttribute) {
    switch attribute {
    case .uid(let value): uid = value.rawValue
    case .flags(let value): flags = value
    case .envelope(let value): envelope = value
    case .internalDate(let value): internalDate = value
    case .rfc822Size(let value): size = value
    case .fetchModificationSequence(let value): modSequence = UInt64(value)
    case .body(let structure, _):
      bodyStructureArrived = true
      if case .valid(let value) = structure { bodyStructure = value }
    case .nilBody(let kind) where Self.isReferencesSection(kind): referencesField = []
    default: break
    }
  }

  static func isReferencesSection(_ kind: StreamingKind) -> Bool {
    if case .headerFields = kind.sectionSpecifier.kind { return true }
    return false
  }

  /// Appends streamed bytes of the References section, keeping at most `limit` bytes (a longer
  /// References header is cut; the IDs read so far are kept).
  mutating func appendReferences(_ bytes: some Sequence<UInt8>, limit: Int) {
    var field = referencesField ?? []
    for byte in bytes where field.count < limit { field.append(byte) }
    referencesField = field
  }

  /// Adds what `later`, a later FETCH response for the same message, carries; its values win.
  mutating func merge(_ later: FetchAssembly) {
    uid = later.uid ?? uid
    flags = later.flags ?? flags
    envelope = later.envelope ?? envelope
    internalDate = later.internalDate ?? internalDate
    size = later.size ?? size
    modSequence = later.modSequence ?? modSequence
    bodyStructure = later.bodyStructure ?? bodyStructure
    bodyStructureArrived = bodyStructureArrived || later.bodyStructureArrived
    referencesField = later.referencesField ?? referencesField
  }

  /// Whether every attribute a header fetch asked for has arrived.
  func isComplete(items: HeaderItems, withModSequence: Bool) -> Bool {
    guard uid != nil, flags != nil, internalDate != nil, size != nil else { return false }
    if withModSequence, modSequence == nil { return false }
    if items == .full, envelope == nil || !bodyStructureArrived || referencesField == nil {
      return false
    }
    return true
  }

  /// Whether this carries any header data beyond UID, FLAGS and MODSEQ (which unsolicited
  /// flag updates also carry).
  var hasHeaderData: Bool {
    envelope != nil || internalDate != nil || size != nil || bodyStructureArrived
      || referencesField != nil
  }

  /// The header, or `nil` when the UID or the INTERNALDATE is missing or invalid. Callers check
  /// ``isComplete(items:withModSequence:)`` first.
  func header(items: HeaderItems) -> FetchedHeader? {
    guard let uid, uid != 0, let internalDate, let received = Self.date(internalDate) else {
      return nil
    }
    if items == .full, envelope == nil { return nil }
    let (systemFlags, keywords) = Self.mapFlags(flags ?? [])
    var header = MessageHeader(
      uid: uid, receivedDate: received, size: size.map(Int64.init), flags: systemFlags,
      keywords: keywords)
    if let envelope {
      header.subject = envelope.subject.map { HeaderText.decode(Array($0.readableBytesView)) }
      header.from = Self.addresses(envelope.from)
      header.to = Self.addresses(envelope.to)
      header.cc = Self.addresses(envelope.cc)
      header.bcc = Self.addresses(envelope.bcc)
      header.replyTo = Self.addresses(envelope.reply)
      header.messageIDHeader = envelope.messageID.flatMap { Self.nonEmpty(String($0)) }
      header.inReplyTo = envelope.inReplyTo.flatMap { Self.nonEmpty(String($0)) }
      header.sentDate = envelope.date.flatMap { MessageDate.parse(String($0)) }
    }
    if let referencesField {
      header.references = Self.messageIDs(inHeaderField: referencesField)
    }
    if let bodyStructure {
      header.bodyStructure = MIMEStructure(root: MIMEPart(bodyStructure)).encoded()
    }
    return FetchedHeader(header: header, modSequence: modSequence)
  }

  /// A flag change, or `nil` when this FETCH carries no UID or no flags.
  func change() -> MailboxChange? {
    guard let uid, let flags else { return nil }
    let (systemFlags, keywords) = Self.mapFlags(flags)
    return .flags(uid: uid, flags: systemFlags, keywords: keywords, modSequence: modSequence)
  }

  // MARK: Mapping

  static func date(_ date: ServerMessageDate) -> Date? {
    let parts = date.components
    return MessageDate.make(
      year: parts.year, month: parts.month, day: parts.day, hour: parts.hour,
      minute: parts.minute, second: parts.second, zoneMinutes: parts.zoneMinutes)
  }

  /// System flags and keywords. `\Recent` and unknown `\` flags are dropped.
  static func mapFlags(_ flags: [Flag]) -> (MessageFlags, Set<String>) {
    var system: MessageFlags = []
    var keywords: Set<String> = []
    for flag in flags {
      let text = String(flag)
      switch text.lowercased() {
      case "\\seen": system.insert(.seen)
      case "\\answered": system.insert(.answered)
      case "\\flagged": system.insert(.flagged)
      case "\\deleted": system.insert(.deleted)
      case "\\draft": system.insert(.draft)
      default:
        if !text.hasPrefix("\\") { keywords.insert(text) }
      }
    }
    return (system, keywords)
  }

  /// Addresses of an ENVELOPE address list; group members are listed in place of their group.
  static func addresses(_ list: [EmailAddressListElement]) -> [MailModel.EmailAddress] {
    var result: [MailModel.EmailAddress] = []
    for element in list {
      switch element {
      case .singleAddress(let address):
        if let mapped = map(address) { result.append(mapped) }
      case .group(let group):
        result.append(contentsOf: group.children.compactMap(map))
      }
    }
    return result
  }

  private static func map(_ address: NIOIMAP.EmailAddress) -> MailModel.EmailAddress? {
    let mailbox = address.mailbox.map { HeaderText.plainText(Array($0.readableBytesView)) }
    let host = address.host.map { HeaderText.plainText(Array($0.readableBytesView)) }
    let addressText: String
    switch (mailbox, host) {
    case (let mailbox?, let host?) where !host.isEmpty: addressText = "\(mailbox)@\(host)"
    case (let mailbox?, _): addressText = mailbox
    default: return nil
    }
    let name = address.personName.map { HeaderText.decode(Array($0.readableBytesView)) }
    return MailModel.EmailAddress(name: name.flatMap(nonEmpty), address: addressText)
  }

  /// The `<...>` message IDs in a header field such as `References: <a@x> <b@y>`.
  static func messageIDs(inHeaderField raw: [UInt8]) -> [String] {
    let text = HeaderText.plainText(HeaderText.unfold(raw))
    var body = Substring(text)
    if let colon = body.firstIndex(of: ":") { body = body[body.index(after: colon)...] }
    var ids: [String] = []
    var current: String?
    for character in body {
      if character == "<" {
        current = "<"
      } else if character == ">", var id = current {
        id.append(">")
        ids.append(id)
        current = nil
      } else if current != nil, !character.isWhitespace {
        current?.append(character)
      }
    }
    return ids
  }

  private static func nonEmpty(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? nil : trimmed
  }
}
