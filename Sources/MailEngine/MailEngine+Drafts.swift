import Foundation
import MailContent
import MailModel
import MailStore
import MailSync

/// Drafts (0027): messages being written, kept on this device only, each for one account
/// (0011: sending from another account means a new draft). A draft holds plain text and its
/// header fields (``MailModel/DraftContent``) and attachments copied into the store, so that
/// moving or deleting the user's file afterwards changes nothing.
///
/// A reply or a forward starts from the original message, read as ``readMessage(_:remoteImages:options:progress:)``
/// reads it: its stored body, or the body fetched from the server now. When the body cannot be
/// had (offline, or the server no longer has it), the call fails with that error and makes no
/// draft: a forward never starts without the original's attachments, and a reply never without
/// its quote and thread headers.
///
/// A message the outbox returned (0026) is a draft too (``MailModel/Draft/returned``): its text
/// and attachments are still in the message as it was written until
/// ``restoreReturnedMessage(_:)`` puts them back into the draft. Open such a draft with that
/// call before showing it for editing; editing it, adding an attachment to it, and sending it
/// restore it first by themselves.
///
/// Every call here needs the bodies directory the engine was made with (the outgoing files
/// live there); without one it fails with ``ComposeError/noMessageStorage``. They need no
/// started engine, and run off the engine's actor (``start()``, ``stop()`` and the actions do
/// not wait for them, nor they for those).
///
/// Errors common to every call: ``MailModel/OutgoingMailError/draftNotFound(_:)`` for a draft
/// that is not stored (never made, sent, or discarded); ``MailStore/MailStoreError/accountNotFound(_:)``
/// for an account that is not stored; ``MailStore/BodyFileError`` when an outgoing file cannot
/// be written; the store's errors.
extension MailEngine {
  // MARK: Reading drafts

  /// The draft with this identifier, or `nil` when it is not stored.
  public nonisolated func draft(_ id: DraftID) async throws -> Draft? {
    try await database.draft(id)
  }

  /// An account's drafts, the last saved first. Messages the outbox returned are among them
  /// (``MailModel/Draft/returned`` says why each came back).
  public nonisolated func drafts(of account: AccountID) async throws -> [Draft] {
    try await database.drafts(of: account)
  }

  /// An account's drafts as ``drafts(of:)`` lists them: first the current list, then a new one
  /// after each change (in this process or another). Only the newest unread list is kept.
  /// Empty for an account that is not stored.
  public nonisolated func draftUpdates(of account: AccountID)
    -> some AsyncSequence<[Draft], any Error> & Sendable
  {
    database.observeDrafts(of: account)
  }

  // MARK: Making drafts

  /// Makes a new draft for `account`: a new message, not a reply or a forward.
  ///
  /// Nothing is checked here (an address that cannot be sent to is refused when the draft is
  /// sent): a draft may be saved half written.
  ///
  /// - Returns: The stored draft.
  public nonisolated func createDraft(
    for account: AccountID, to: [EmailAddress] = [], cc: [EmailAddress] = [],
    bcc: [EmailAddress] = [], subject: String? = nil, text: String = ""
  ) async throws -> Draft {
    _ = try outgoingStorage()
    let content = DraftContent(to: to, cc: cc, bcc: bcc, subject: subject, text: text)
    let id = try await database.createDraft(content, for: account, at: clock.now)
    return try await existingDraft(id)
  }

  /// Makes a draft that replies to a stored message, from the message's account
  /// (``MailContent/MessageResponses/reply(to:all:from:date:text:zoneOffsetMinutes:wording:formattedDate:htmlText:)``):
  /// to its Reply-To or From (with `all`, also its To and Cc, the account's own address left
  /// out), subject with one "Re: ", In-Reply-To and References for the thread, and `text`
  /// above the quoted original.
  ///
  /// A reply can have no recipient: an original whose From and Reply-To cannot be written
  /// (no domain, a malformed header) gives a draft with an empty To. The draft is made anyway;
  /// sending it fails with ``ComposeError/noRecipients`` until the user adds one.
  ///
  /// Once the reply is sent, its original is marked answered (through the queue of the user's
  /// actions, 0020).
  ///
  /// - Throws: ``MailSync/BodyFetchError`` when the original's body is neither stored nor can
  ///   be fetched now (``MailSync/BodyFetchError/Kind/notAvailableOffline`` offline,
  ///   ``MailSync/BodyFetchError/Kind/messageNotFound`` for a message that is not stored); no
  ///   draft is made then.
  public nonisolated func createReply(
    to message: MessageID, all: Bool = false, text: String = "",
    style: ResponseStyle = ResponseStyle()
  ) async throws -> Draft {
    _ = try outgoingStorage()
    let opened = try await readMessage(message, remoteImages: .blocked, options: style.reading)
    let account = try await storedAccount(opened.accountID)
    let now = clock.now
    let reply = MessageResponses.reply(
      to: opened.content, all: all, from: Self.identity(of: account), date: now, text: text,
      zoneOffsetMinutes: style.zoneOffsetMinutes, wording: style.wording,
      formattedDate: opened.content.date.flatMap { style.formattedDate?($0) })
    let content = DraftContent(
      kind: all ? .replyAll : .reply, originalMessage: message,
      inReplyTo: reply.inReplyTo.first, references: reply.references, to: reply.to,
      cc: reply.cc, subject: reply.subject, text: reply.text)
    let id = try await database.createDraft(content, for: account.id, at: now)
    return try await existingDraft(id)
  }

  /// Makes a draft that forwards a stored message, from the message's account
  /// (``MailContent/MessageResponses/forward(_:from:date:text:zoneOffsetMinutes:wording:formattedDate:htmlText:attachmentSource:)``):
  /// no recipient yet, subject with one "Fwd: ", `text` above a header block and the
  /// original's text, and every one of the original's attachments (attached messages and the
  /// images its HTML showed in place included) copied into the draft as attachments.
  ///
  /// The attachments are decoded a piece at a time into files, never held in memory whole.
  /// The draft appears with all of them or not at all: when one cannot be copied, the call
  /// fails and leaves no draft.
  ///
  /// - Throws: ``MailSync/BodyFetchError`` when the original's body is neither stored nor can
  ///   be fetched now (offline: ``MailSync/BodyFetchError/Kind/notAvailableOffline``); no draft
  ///   is made then, rather than one missing the original's attachments.
  ///   ``AttachmentSaveError`` when an attachment cannot be decoded into a temporary file.
  public nonisolated func createForward(
    of message: MessageID, text: String = "", style: ResponseStyle = ResponseStyle()
  ) async throws -> Draft {
    let storage = try outgoingStorage()
    let opened = try await readMessage(message, remoteImages: .blocked, options: style.reading)
    let account = try await storedAccount(opened.accountID)
    let now = clock.now
    let scratch = try ScratchDirectory()
    defer { scratch.remove() }
    var index = 0
    let forward = try MessageResponses.forward(
      opened.content, from: Self.identity(of: account), date: now, text: text,
      zoneOffsetMinutes: style.zoneOffsetMinutes, wording: style.wording,
      formattedDate: opened.content.date.flatMap { style.formattedDate?($0) }
    ) { part in
      index += 1
      let url = scratch.file("attachment-\(index)")
      try AttachmentFile.create(at: url, from: { part.decodedChunks() })
      return .file(url)
    }
    let content = DraftContent(
      kind: .forward, originalMessage: message, subject: forward.subject, text: forward.text)
    let attachments = forward.attachments.map(StoredAttachment.init)
    let id = try await storeNewDraft(
      content, attachments: attachments, account: account.id, at: now, storage)
    return try await existingDraft(id)
  }

  // MARK: Changing drafts

  /// Saves a draft's recipients, subject and text, replacing what it held. What it is written
  /// as (new, reply, forward), its original and its thread headers stay.
  ///
  /// A message the outbox returned is restored first (``restoreReturnedMessage(_:)``), so that
  /// its attachments come back; its text is then the `text` given here.
  ///
  /// - Returns: The stored draft.
  @discardableResult
  public nonisolated func updateDraft(
    _ id: DraftID, to: [EmailAddress], cc: [EmailAddress], bcc: [EmailAddress],
    subject: String?, text: String
  ) async throws -> Draft {
    _ = try outgoingStorage()
    var draft = try await existingDraft(id)
    if draft.returned?.file != nil { draft = try await restoreReturnedMessage(id) }
    var content = draft.content
    content.to = to
    content.cc = cc
    content.bcc = bcc
    content.subject = subject
    content.text = text
    try await database.updateDraft(id, content, at: clock.now)
    return try await existingDraft(id)
  }

  /// Attaches a copy of the file at `file` to a draft. The copy is made now, read a piece at a
  /// time: moving, changing or deleting the file afterwards changes nothing.
  ///
  /// - Parameters:
  ///   - name: The file name the recipient sees; by default the file's own.
  ///   - mediaType: Its media type; by default from the name's extension
  ///     (``MailContent/MediaTypes/type(forFileName:)``). It may carry a `charset` parameter
  ///     (`text/plain; charset=iso-8859-1`), written with the attachment.
  /// - Returns: The attachment, as the draft lists it.
  /// - Throws: ``ComposeError/attachmentNotAFile(path:)`` for a path that is not a readable
  ///   regular file (after following symbolic links).
  @discardableResult
  public nonisolated func addAttachment(
    _ file: URL, name: String? = nil, mediaType: String? = nil, to draft: DraftID
  ) async throws -> DraftAttachment {
    let storage = try outgoingStorage()
    var stored = try await existingDraft(draft)
    if stored.returned?.file != nil { stored = try await restoreReturnedMessage(draft) }
    let source = file.resolvingSymlinksInPath()
    guard Self.isRegularFile(source) else {
      throw ComposeError.attachmentNotAFile(path: file.path)
    }
    let attachmentName = name ?? file.lastPathComponent
    let type = mediaType ?? MediaTypes.type(forFileName: attachmentName)
    let now = clock.now
    let database = self.database
    let id = try await storage.storeOutgoingFiles([.copy(of: source)], of: stored.accountID) {
      files in
      try await database.addDraftAttachment(
        files[0], name: attachmentName, mediaType: type, to: draft, at: now)
    }
    guard let attachment = try await existingDraft(draft).attachments.first(where: { $0.id == id })
    else { throw OutgoingMailError.draftAttachmentNotFound(id) }
    return attachment
  }

  /// Removes an attachment from a draft; its copy is deleted.
  ///
  /// - Throws: ``MailModel/OutgoingMailError/draftAttachmentNotFound(_:)`` for an attachment
  ///   that is not stored.
  public nonisolated func removeAttachment(_ attachment: DraftAttachmentID, from draft: DraftID)
    async throws
  {
    let storage = try outgoingStorage()
    let stored = try await existingDraft(draft)
    guard stored.attachments.contains(where: { $0.id == attachment }) else {
      throw OutgoingMailError.draftAttachmentNotFound(attachment)
    }
    try await database.removeDraftAttachment(attachment, at: clock.now)
    try? await storage.collectOutgoingFiles(account: stored.accountID)
  }

  /// Discards a draft with its attachments (their copies are deleted). Does nothing for a
  /// draft that is not stored.
  public nonisolated func discardDraft(_ id: DraftID) async throws {
    let storage = try outgoingStorage()
    guard let draft = try await database.draft(id) else { return }
    try await database.deleteDraft(id)
    try? await storage.collectOutgoingFiles(account: draft.accountID)
  }

  /// Puts the text and attachments of a message the outbox returned back into its draft, from
  /// the message as it was written (``MailModel/ReturnedMessage/file``), which is then let go.
  /// The reason it came back stays in ``MailModel/Draft/returned``. A draft that holds no such
  /// message (a draft the user started, or one restored before) is returned as it is.
  ///
  /// - Returns: The stored draft.
  /// - Throws: ``ComposeError/returnedMessageUnreadable(_:)`` when the message's file cannot
  ///   be read.
  @discardableResult
  public nonisolated func restoreReturnedMessage(_ id: DraftID) async throws -> Draft {
    let storage = try outgoingStorage()
    let draft = try await existingDraft(id)
    guard let file = draft.returned?.file else { return draft }
    let data: Data
    do {
      data = try Data(contentsOf: storage.outgoingFileURL(file), options: .mappedIfSafe)
    } catch {
      throw ComposeError.returnedMessageUnreadable(id)
    }
    let parsed = MessageParser().parse(data)
    let scratch = try ScratchDirectory()
    defer { scratch.remove() }
    var attachments: [StoredAttachment] = []
    for (offset, part) in parsed.attachments.enumerated() {
      let url = scratch.file("attachment-\(offset + 1)")
      try AttachmentFile.create(at: url, from: { part.decodedChunks() })
      attachments.append(
        StoredAttachment(
          url: url,
          name: AttachmentFileName.safe(
            part.fileName, index: offset + 1, mediaType: part.mediaType),
          mediaType: Self.storedMediaType(
            part.mediaType, charset: part.mediaType.hasPrefix("text/") ? part.charset : nil)))
    }
    var restored = draft.content
    restored.text = parsed.plainText ?? ""
    let content = restored
    let copies = attachments
    let now = clock.now
    let database = self.database
    // Attachments of an earlier restore that a crash cut short are replaced.
    let earlier = draft.attachments.map(\.id)
    try await storage.storeOutgoingFiles(copies.map { .copy(of: $0.url) }, of: draft.accountID) {
      files in
      for attachment in earlier { try await database.removeDraftAttachment(attachment, at: now) }
      for (file, attachment) in zip(files, copies) {
        try await database.addDraftAttachment(
          file, name: attachment.name, mediaType: attachment.mediaType, to: id, at: now)
      }
      try await database.updateDraft(id, content, at: now, releasingReturnedFile: true)
    }
    try? await storage.collectOutgoingFiles(account: draft.accountID)
    return try await existingDraft(id)
  }

  // MARK: Support

  /// The outgoing files' store, or ``ComposeError/noMessageStorage``.
  nonisolated func outgoingStorage() throws -> BodyStore {
    guard let outgoingFiles else { throw ComposeError.noMessageStorage }
    return outgoingFiles
  }

  nonisolated func existingDraft(_ id: DraftID) async throws -> Draft {
    guard let draft = try await database.draft(id) else {
      throw OutgoingMailError.draftNotFound(id)
    }
    return draft
  }

  nonisolated func storedAccount(_ id: AccountID) async throws -> Account {
    guard let account = try await database.account(id) else {
      throw MailStoreError.accountNotFound(id)
    }
    return account
  }

  /// Who an account's messages are from: its address (white space at its ends removed), named
  /// with the account's display name unless that is empty or the address itself.
  static func identity(of account: Account) -> EmailAddress {
    let address = account.emailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = MessageResponses.singleLine(account.displayName).trimmingCharacters(
      in: .whitespaces)
    let named =
      !name.isEmpty
      && !MessageResponses.sameAddress(EmailAddress(address: name), EmailAddress(address: address))
    return EmailAddress(name: named ? name : nil, address: address)
  }

  /// A file to copy into a draft as an attachment.
  struct StoredAttachment: Sendable {
    var url: URL
    var name: String
    var mediaType: String

    init(url: URL, name: String, mediaType: String) {
      self.url = url
      self.name = name
      self.mediaType = mediaType
    }

    /// A forward's attachment, whose source is a file.
    init(_ attachment: OutgoingAttachment) {
      guard case .file(let url) = attachment.source else {
        preconditionFailure("a forward's attachments are files")
      }
      self.init(
        url: url, name: attachment.fileName,
        mediaType: MailEngine.storedMediaType(attachment.mediaType, charset: attachment.charset))
    }
  }

  /// Stores a new draft with its attachments: the draft appears with all of them, or the call
  /// fails and leaves none.
  private nonisolated func storeNewDraft(
    _ content: DraftContent, attachments: [StoredAttachment], account: AccountID, at now: Date,
    _ storage: BodyStore
  ) async throws -> DraftID {
    let database = self.database
    return try await storage.storeOutgoingFiles(
      attachments.map { .copy(of: $0.url) }, of: account
    ) { files in
      let draft = try await database.createDraft(content, for: account, at: now)
      do {
        for (file, attachment) in zip(files, attachments) {
          try await database.addDraftAttachment(
            file, name: attachment.name, mediaType: attachment.mediaType, to: draft, at: now)
        }
      } catch {
        try? await database.deleteDraft(draft)
        throw error
      }
      return draft
    }
  }

  /// A media type as a draft stores it: with its charset as a parameter, when it has one.
  static func storedMediaType(_ type: String, charset: String?) -> String {
    guard let charset, !charset.isEmpty else { return type }
    return "\(type); charset=\(charset)"
  }

  /// A stored media type split into the type and its charset parameter.
  static func splitMediaType(_ stored: String) -> (type: String, charset: String?) {
    let pieces = stored.split(separator: ";", omittingEmptySubsequences: false)
    let type = pieces[0].trimmingCharacters(in: .whitespaces)
    var charset: String?
    for piece in pieces.dropFirst() {
      let parameter = piece.trimmingCharacters(in: .whitespaces)
      guard let equals = parameter.firstIndex(of: "="),
        parameter[..<equals].trimmingCharacters(in: .whitespaces).lowercased() == "charset"
      else { continue }
      var value = parameter[parameter.index(after: equals)...].trimmingCharacters(
        in: .whitespaces)
      if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
        value = String(value.dropFirst().dropLast())
      }
      if !value.isEmpty { charset = value }
    }
    return (type, charset)
  }

  static func isRegularFile(_ url: URL) -> Bool {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
      attributes[.type] as? FileAttributeType == .typeRegular
    else { return false }
    return FileManager.default.isReadableFile(atPath: url.path)
  }
}

/// How a reply's quote or a forward's header block is worded, and how the original is read.
public struct ResponseStyle: Sendable {
  /// The words of the attribution line and the header block.
  public var wording: MessageResponses.Wording
  /// The zone of dates written there, in minutes east of UTC (UTC by default, so that the text
  /// does not tell where the user is).
  public var zoneOffsetMinutes: Int
  /// Writes the original's date as the attribution line and the header block show it (in the
  /// user's language, say); `nil` for the English form in ``zoneOffsetMinutes``.
  public var formattedDate: (@Sendable (Date) -> String)?
  /// How the original is read.
  public var reading: MessageReadingOptions

  /// Creates a style; by default English, dates in UTC.
  public init(
    wording: MessageResponses.Wording = .english, zoneOffsetMinutes: Int = 0,
    formattedDate: (@Sendable (Date) -> String)? = nil,
    reading: MessageReadingOptions = MessageReadingOptions()
  ) {
    self.wording = wording
    self.zoneOffsetMinutes = zoneOffsetMinutes
    self.formattedDate = formattedDate
    self.reading = reading
  }
}

/// A temporary folder, owner-only, for files on their way into the store.
struct ScratchDirectory {
  let url: URL

  init() throws {
    url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "mail-compose-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

  func file(_ name: String) -> URL { url.appendingPathComponent(name, isDirectory: false) }

  func remove() { try? FileManager.default.removeItem(at: url) }
}
