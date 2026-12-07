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
/// call before showing it for editing, or show it unchanged with
/// ``returnedMessageContent(of:)``; editing it, adding an attachment to it and moving it to
/// another account restore it first by themselves, and sending it sends what it holds.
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
  /// The draft appears with all of them or not at all (one transaction of the store): when one
  /// cannot be copied, the call fails and leaves no draft.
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
    let scratch = try ScratchDirectory(in: storage)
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
  ///   regular file (after following symbolic links). ``MailContent/MessageWriterError`` for a
  ///   media type or name the message could not be written with
  ///   (``MailContent/MessageWriterError/invalidMediaType(_:)``,
  ///   ``MailContent/MessageWriterError/unsupportedAttachmentType(_:)``, a line break); checked
  ///   before anything is stored, so the draft never holds an attachment that cannot be sent.
  @discardableResult
  public nonisolated func addAttachment(
    _ file: URL, name: String? = nil, mediaType: String? = nil, to draft: DraftID
  ) async throws -> DraftAttachment {
    let storage = try outgoingStorage()
    var stored = try await existingDraft(draft)
    let source = file.resolvingSymlinksInPath()
    guard Self.isRegularFile(source) else {
      throw ComposeError.attachmentNotAFile(path: file.path)
    }
    let attachmentName = name ?? file.lastPathComponent
    let type = mediaType ?? MediaTypes.type(forFileName: attachmentName)
    try Self.checkAttachment(name: attachmentName, mediaType: type)
    if stored.returned?.file != nil { stored = try await restoreReturnedMessage(draft) }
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
  /// The draft takes the text and attachments in one transaction of the store, and only while
  /// it still holds the message: calls made at once (in this process or another) restore it
  /// once, and the others return it as the first left it. A call that finds the message's file
  /// already deleted by the restore that came first returns the draft as that restore left it,
  /// never ``ComposeError/returnedMessageUnreadable(_:)``.
  ///
  /// - Returns: The stored draft.
  /// - Throws: ``ComposeError/returnedMessageUnreadable(_:)`` when the message's file cannot
  ///   be read while the draft still holds it.
  @discardableResult
  public nonisolated func restoreReturnedMessage(_ id: DraftID) async throws -> Draft {
    let storage = try outgoingStorage()
    let draft = try await existingDraft(id)
    guard let file = draft.returned?.file else { return draft }
    guard let returned = try await readReturnedMessageUnlessRestored(draft, file: file, storage)
    else { return try await existingDraft(id) }
    let scratch = try ScratchDirectory(in: storage)
    defer { scratch.remove() }
    let copies = try returned.decodedAttachments(into: scratch)
    let content = returned.content
    let now = clock.now
    let database = self.database
    try await storage.storeOutgoingFiles(copies.map { .copy(of: $0.url) }, of: draft.accountID) {
      files in
      try await database.restoreReturnedDraft(
        id, content, attachments: Self.newAttachments(files, copies), releasing: file, at: now)
    }
    // The returned message's file, or the copies of a restore that came second.
    try? await storage.collectOutgoingFiles(account: draft.accountID)
    return try await existingDraft(id)
  }

  /// What a message the outbox returned holds (its text, recipients, subject and attachments),
  /// read from its file without changing the draft or storing anything: for showing it before
  /// the user edits it. `nil` for a draft that holds no such message (its content is the
  /// draft's own); also `nil` when the message's file could not be read because, after the
  /// draft was read, the draft was restored (``restoreReturnedMessage(_:)``), sent or
  /// discarded.
  ///
  /// - Throws: ``ComposeError/returnedMessageUnreadable(_:)`` when the message's file cannot
  ///   be read.
  public nonisolated func returnedMessageContent(of id: DraftID) async throws
    -> ReturnedMessageContent?
  {
    let storage = try outgoingStorage()
    let draft = try await existingDraft(id)
    guard let file = draft.returned?.file else { return nil }
    // Restored meanwhile: its content is the draft's own now.
    guard let returned = try await readReturnedMessageUnlessRestored(draft, file: file, storage)
    else { return nil }
    return ReturnedMessageContent(
      content: returned.content,
      attachments: returned.attachments.map { attachment in
        var size: Int64 = 0
        for chunk in attachment.part.decodedChunks() { size += Int64(chunk.count) }
        return ReturnedAttachment(
          name: attachment.name, mediaType: attachment.mediaType, size: size)
      })
  }

  /// The file holding a draft attachment's copy, for showing or opening it. Read it only: the
  /// store owns it, and deletes it when the attachment is removed or its draft is sent or
  /// discarded.
  public nonisolated func attachmentFileURL(_ attachment: DraftAttachment) throws -> URL {
    try outgoingStorage().outgoingFileURL(attachment.file)
  }

  /// Moves a new message's draft to another account (the user chose another From; 0011): it
  /// keeps its identifier, recipients, subject and text, and its attachments are copied into
  /// the new account's files (each gets a new identifier; the old copies are deleted). A
  /// returned message is restored first (``restoreReturnedMessage(_:)``); it keeps the reason
  /// it came back for when that is about the message (an address refused for good, too large,
  /// taken back), and is no longer returned when it was the old account's server's answer about
  /// the account or for now (a rejected password, a sender or other permanent refusal, a
  /// refusal for now, the recipient limit), which the new account's server may not give.
  ///
  /// A reply, a reply to all or a forward is sent from the account that holds the original
  /// (0026) and is never moved: the call fails with
  /// ``MailModel/OutgoingMailError/responseCannotChangeAccount(_:kind:)`` and changes nothing.
  /// That holds as well for one an earlier build moved (it no longer points at its original):
  /// it stays in the account it was moved to, where it can still be opened, sent and discarded.
  ///
  /// The move is one transaction of the store; the files are copied before it. A draft saved
  /// meanwhile is read again and moved as saved (up to three times). A draft already in
  /// `account` is returned as it is, whatever it is.
  ///
  /// - Returns: The stored draft.
  /// - Throws: ``MailModel/OutgoingMailError/responseCannotChangeAccount(_:kind:)`` for a reply
  ///   or forward; ``MailModel/OutgoingMailError/draftChanged(_:)`` when the draft kept changing
  ///   while it was moved; a file error when an attachment's copy cannot be read or written
  ///   (an attachment removed meanwhile, say). The draft then stays in its account, unchanged
  ///   by this call; copies already made are deleted.
  @discardableResult
  public nonisolated func moveDraft(_ id: DraftID, to account: AccountID) async throws -> Draft {
    let storage = try outgoingStorage()
    _ = try await storedAccount(account)
    let database = self.database
    for attempt in 1...Self.draftReadAttempts {
      var draft = try await existingDraft(id)
      // What a draft is written as never changes, so this holds for every attempt.
      if draft.accountID != account, draft.content.kind != .new {
        throw OutgoingMailError.responseCannotChangeAccount(id, kind: draft.content.kind)
      }
      if draft.returned?.file != nil { draft = try await restoreReturnedMessage(id) }
      guard draft.accountID != account else { return draft }
      let expected = draft
      let copies = draft.attachments.map {
        StoredAttachment(
          url: storage.outgoingFileURL($0.file), name: $0.name, mediaType: $0.mediaType)
      }
      let now = clock.now
      do {
        try await storage.storeOutgoingFiles(copies.map { .copy(of: $0.url) }, of: account) {
          files in
          try await database.moveDraft(
            id, expecting: expected, to: account,
            attachments: Self.newAttachments(files, copies), at: now)
        }
      } catch OutgoingMailError.draftChanged(id) where attempt < Self.draftReadAttempts {
        try? await storage.collectOutgoingFiles(account: account)
        continue
      } catch {
        try? await storage.collectOutgoingFiles(account: account)
        throw error
      }
      try? await storage.collectOutgoingFiles(account: expected.accountID)
      return try await existingDraft(id)
    }
    throw OutgoingMailError.draftChanged(id)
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

  /// How many times a call that read a draft reads it again when it changed meanwhile.
  static let draftReadAttempts = 3

  /// Stores a new draft with its attachments in one transaction: the draft appears with all of
  /// them, or the call fails and leaves none.
  private nonisolated func storeNewDraft(
    _ content: DraftContent, attachments: [StoredAttachment], account: AccountID, at now: Date,
    _ storage: BodyStore
  ) async throws -> DraftID {
    let database = self.database
    return try await storage.storeOutgoingFiles(
      attachments.map { .copy(of: $0.url) }, of: account
    ) { files in
      try await database.createDraft(
        content, attachments: Self.newAttachments(files, attachments), for: account, at: now)
    }
  }

  static func newAttachments(_ files: [OutgoingFile], _ attachments: [StoredAttachment])
    -> [NewDraftAttachment]
  {
    zip(files, attachments).map {
      NewDraftAttachment(file: $0, name: $1.name, mediaType: $1.mediaType)
    }
  }

  /// A returned message as read from its file: the draft's content with the message's text,
  /// and its attachments, not yet decoded.
  struct ReturnedParts {
    struct Attachment {
      var name: String
      var mediaType: String
      var part: MessagePart
    }

    var content: DraftContent
    var attachments: [Attachment]

    /// Decodes the attachments into files of `scratch`, a piece at a time.
    func decodedAttachments(into scratch: ScratchDirectory) throws -> [StoredAttachment] {
      try attachments.enumerated().map { offset, attachment in
        let url = scratch.file("attachment-\(offset + 1)")
        try AttachmentFile.create(at: url, from: { attachment.part.decodedChunks() })
        return StoredAttachment(url: url, name: attachment.name, mediaType: attachment.mediaType)
      }
    }
  }

  /// Reads the returned message of `draft` (as read from the store, holding `file`), or `nil`
  /// when the draft no longer holds that file: another call restored it (or the draft was
  /// discarded) since it was read, and the file, let go of, was deleted. Changes nothing.
  ///
  /// A call made at the same time as a restore (``restoreReturnedMessage(_:)``, or an edit or
  /// a move, which restore first) can read the draft before the restore commits and its file
  /// after the restore deleted it; it then reads the draft again here instead of reporting the
  /// message unreadable.
  ///
  /// - Throws: ``ComposeError/returnedMessageUnreadable(_:)`` when the draft still holds the
  ///   file and it cannot be read.
  nonisolated func readReturnedMessageUnlessRestored(
    _ draft: Draft, file: OutgoingFile, _ storage: BodyStore
  ) async throws -> ReturnedParts? {
    if let hook = returnedFileReadTestHook.withLock({ $0 }) { try await hook(draft.id) }
    do {
      return try readReturnedMessage(draft, file: file, storage)
    } catch ComposeError.returnedMessageUnreadable(let id) where id == draft.id {
      guard try await database.draft(draft.id)?.returned?.file != file else {
        throw ComposeError.returnedMessageUnreadable(id)
      }
      return nil
    }
  }

  /// Reads a returned message's file; changes nothing.
  nonisolated func readReturnedMessage(
    _ draft: Draft, file: OutgoingFile, _ storage: BodyStore
  ) throws -> ReturnedParts {
    let data: Data
    do {
      data = try Data(contentsOf: storage.outgoingFileURL(file), options: .mappedIfSafe)
    } catch {
      throw ComposeError.returnedMessageUnreadable(draft.id)
    }
    let parsed = MessageParser().parse(data)
    var content = draft.content
    content.text = parsed.plainText ?? ""
    return ReturnedParts(
      content: content,
      attachments: parsed.attachments.enumerated().map { offset, part in
        ReturnedParts.Attachment(
          name: AttachmentFileName.safe(
            part.fileName, index: offset + 1, mediaType: part.mediaType),
          mediaType: Self.storedMediaType(
            part.mediaType, charset: part.mediaType.hasPrefix("text/") ? part.charset : nil),
          part: part)
      })
  }

  /// Throws what writing a message with an attachment of this name and media type would
  /// throw (``MailContent/MessageWriterError``); writes nothing.
  static func checkAttachment(name: String, mediaType: String) throws {
    let (type, charset) = splitMediaType(mediaType)
    let probe = EmailAddress(address: "probe@example.invalid")
    let message = OutgoingMessage(
      from: probe, to: [probe], date: Date(timeIntervalSince1970: 0),
      attachments: [
        OutgoingAttachment(source: .data(Data()), fileName: name, mediaType: type, charset: charset)
      ])
    var sink = DataMessageSink()
    var random = SystemRandomNumberGenerator()
    _ = try MessageWriter().write(message, to: &sink, random: &random)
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

/// A temporary folder, owner-only, for files on their way into the store (a message being
/// written, attachments being decoded). It lives in the data directory's
/// ``ScratchDirectory/folderName`` folder, never in the system's temporary directory: mail
/// content stays where the store keeps it. Each call removes its own folder when it ends;
/// what a crash leaves is removed by a later call and by ``MailEngine/start()``, once untouched
/// for ``ScratchDirectory/leftoverAge`` (so never a folder a running call of another process
/// still writes).
struct ScratchDirectory {
  /// The folder in the bodies directory that holds the scratch folders.
  static let folderName = ".compose-scratch"
  /// How long a scratch folder stays untouched before it counts as left by a crash.
  static let leftoverAge: TimeInterval = 86_400

  let url: URL

  init(in storage: BodyStore) throws {
    let root = Self.root(of: storage.directory)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    Self.removeLeftovers(in: storage.directory)
    url = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  }

  func file(_ name: String) -> URL { url.appendingPathComponent(name, isDirectory: false) }

  func remove() { try? FileManager.default.removeItem(at: url) }

  static func root(of directory: URL) -> URL {
    directory.appendingPathComponent(folderName, isDirectory: true)
  }

  /// Removes the scratch folders untouched for ``leftoverAge`` as of `now`.
  static func removeLeftovers(in directory: URL, now: Date = Date()) {
    let root = root(of: directory)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    for name in names {
      let folder = root.appendingPathComponent(name, isDirectory: true)
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: folder.path),
        let modified = attributes[.modificationDate] as? Date,
        now.timeIntervalSince(modified) >= leftoverAge
      else { continue }
      try? FileManager.default.removeItem(at: folder)
    }
  }
}

/// What a message the outbox returned holds, read from its file
/// (``MailEngine/returnedMessageContent(of:)``).
public struct ReturnedMessageContent: Hashable, Sendable {
  /// The draft's recipients, subject and thread headers, with the message's text.
  public var content: DraftContent
  /// The message's attachments, in order.
  public var attachments: [ReturnedAttachment]

  /// Creates a value.
  public init(content: DraftContent, attachments: [ReturnedAttachment]) {
    self.content = content
    self.attachments = attachments
  }
}

/// An attachment of a returned message, as it comes back when the message is restored.
public struct ReturnedAttachment: Hashable, Sendable {
  /// The file name it is restored with.
  public var name: String
  /// Its media type, with a `charset` parameter for text.
  public var mediaType: String
  /// Its decoded size in bytes.
  public var size: Int64

  /// Creates a value.
  public init(name: String, mediaType: String, size: Int64) {
    self.name = name
    self.mediaType = mediaType
    self.size = size
  }
}
