import Foundation
import GRDB
import MailModel

/// Local drafts (0027): kept on this device only, each for one account (choosing another
/// account means a new draft), deleted with their account. A message returned from the outbox
/// is one (``MailModel/Draft/returned``). An attachment is a copy of the user's file, made with
/// ``BodyStore/storeOutgoingFiles(_:of:record:)``, whose `record` adds it to the draft; files a
/// change lets go of are left to ``BodyStore/collectOutgoingFiles(account:)``.
extension MailDatabase {
  /// Stores a new draft.
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)``; ``MailStoreError/messageNotFound(_:)``
  ///   or ``MailStoreError/invalidAction(_:)`` for an original message that is not stored in
  ///   the account.
  @discardableResult
  public func createDraft(_ content: DraftContent, for account: AccountID, at date: Date)
    async throws -> DraftID
  {
    try await writer.write { db in
      try Self.checkAccount(account, db)
      try Self.checkOriginal(content.originalMessage, of: account, db)
      let encoder = JSONEncoder()
      try db.execute(
        sql: """
          INSERT INTO draft (accountId, kind, originalMessageId, inReplyTo, referencesHeader,
            toAddresses, ccAddresses, bccAddresses, subject, body, createdAt, updatedAt)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: StatementArguments(
          [account.rawValue.uuidString] + (try Self.contentArguments(content, encoder))
            + [Rows.millis(date), Rows.millis(date)]))
      return DraftID(rawValue: db.lastInsertedRowID)
    }
  }

  /// Stores a new draft with its attachments, in one transaction: the draft appears with all of
  /// them or not at all. Call it from the `record` of
  /// ``BodyStore/storeOutgoingFiles(_:of:record:)``, which made the files in `account`.
  ///
  /// - Throws: As ``createDraft(_:for:at:)``;
  ///   ``MailModel/OutgoingMailError/outgoingFileOfAnotherAccount(name:)`` for a file written for
  ///   another account.
  @discardableResult
  package func createDraft(
    _ content: DraftContent, attachments: [NewDraftAttachment], for account: AccountID,
    at date: Date
  ) async throws -> DraftID {
    try await writer.write { db in
      try Self.checkAccount(account, db)
      try Self.checkOriginal(content.originalMessage, of: account, db)
      try db.execute(
        sql: """
          INSERT INTO draft (accountId, kind, originalMessageId, inReplyTo, referencesHeader,
            toAddresses, ccAddresses, bccAddresses, subject, body, createdAt, updatedAt)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: StatementArguments(
          [account.rawValue.uuidString] + (try Self.contentArguments(content, JSONEncoder()))
            + [Rows.millis(date), Rows.millis(date)]))
      let draft = DraftID(rawValue: db.lastInsertedRowID)
      try Self.insertAttachments(attachments, of: draft, account: account, db)
      return draft
    }
  }

  /// Puts the text and attachments read from a returned message back into its draft, in one
  /// transaction: the draft takes `content` and exactly `attachments` (any it had are removed),
  /// and lets go of the returned message's file. Does nothing, and returns `false`, when the
  /// draft no longer holds `file` (restored meanwhile, by this process or another). Call it from
  /// the `record` of ``BodyStore/storeOutgoingFiles(_:of:record:)``.
  ///
  /// - Returns: Whether the draft was restored by this call.
  /// - Throws: ``MailModel/OutgoingMailError/draftNotFound(_:)``; as
  ///   ``createDraft(_:attachments:for:at:)``.
  @discardableResult
  package func restoreReturnedDraft(
    _ id: DraftID, _ content: DraftContent, attachments: [NewDraftAttachment],
    releasing file: OutgoingFile, at date: Date
  ) async throws -> Bool {
    try await writer.write { db in
      let account = try Self.draftAccount(id, db)
      guard
        try String.fetchOne(
          db, sql: "SELECT returnedFileName FROM draft WHERE id = ?", arguments: [id.rawValue])
          == file.name
      else { return false }
      try Self.checkOriginal(content.originalMessage, of: account, db)
      try db.execute(sql: "DELETE FROM draftAttachment WHERE draftId = ?", arguments: [id.rawValue])
      try Self.insertAttachments(attachments, of: id, account: account, db)
      var arguments = StatementArguments(try Self.contentArguments(content, JSONEncoder()))
      arguments += [Rows.millis(date), id.rawValue]
      try db.execute(
        sql: """
          UPDATE draft SET kind = ?, originalMessageId = ?, inReplyTo = ?, referencesHeader = ?,
            toAddresses = ?, ccAddresses = ?, bccAddresses = ?, subject = ?, body = ?,
            updatedAt = ?, returnedFileName = NULL, returnedFileSize = NULL
          WHERE id = ?
          """,
        arguments: arguments)
      return true
    }
  }

  /// Moves a draft to another account (the user chose another From), in one transaction: it
  /// keeps its identifier and content; its attachments become `attachments`, files written for
  /// `account` (their old files are let go); its original message, which is the old account's,
  /// is dropped. The engine moves only a new message's draft: a reply or forward stays in its
  /// original's account (0026). A returned message keeps the reason it came back for only when
  /// that reason is about the message, wherever it is sent from
  /// (``returnReasonFollowsTheMessage(_:)``); a refusal of the old account's server is
  /// forgotten, so the draft is no longer returned. Call it from the `record` of
  /// ``BodyStore/storeOutgoingFiles(_:of:record:)``.
  ///
  /// - Parameter expected: The draft as read to copy its attachments: when the stored one
  ///   differs, nothing changes.
  /// - Throws: ``MailModel/OutgoingMailError/draftNotFound(_:)``;
  ///   ``MailModel/OutgoingMailError/draftChanged(_:)``; ``MailStoreError/accountNotFound(_:)``;
  ///   ``MailStoreError/invalidAction(_:)`` for a draft that still holds a returned message's
  ///   file (restore it first).
  package func moveDraft(
    _ id: DraftID, expecting expected: Draft, to account: AccountID,
    attachments: [NewDraftAttachment], at date: Date
  ) async throws {
    try await writer.write { db in
      _ = try Self.draftAccount(id, db)
      try Self.checkAccount(account, db)
      try Self.checkUnchanged(id, expected, db)
      guard expected.returned?.file == nil else {
        throw MailStoreError.invalidAction("a returned message is restored before it is moved")
      }
      try db.execute(sql: "DELETE FROM draftAttachment WHERE draftId = ?", arguments: [id.rawValue])
      try db.execute(
        sql: "UPDATE draft SET accountId = ?, originalMessageId = NULL, updatedAt = ? WHERE id = ?",
        arguments: [account.rawValue.uuidString, Rows.millis(date), id.rawValue])
      if let reason = expected.returned?.reason.reason,
        !Self.returnReasonFollowsTheMessage(reason)
      {
        try db.execute(
          sql: """
            UPDATE draft SET returnReason = NULL, returnedAt = NULL,
              returnedMessageIdHeader = NULL
            WHERE id = ?
            """,
          arguments: [id.rawValue])
      }
      try Self.insertAttachments(attachments, of: id, account: account, db)
    }
  }

  /// Whether a returned message's reason still applies once it is moved to another account:
  /// `true` for what is about the message itself (an address refused for good, a message too
  /// large, one the user took back, one whose file was damaged here), `false` for what the old
  /// account's server answered about the account or for now (a rejected password, a sender or
  /// anything else refused, a refusal for now, the server's recipient limit), which another
  /// account's server may not answer.
  package static func returnReasonFollowsTheMessage(_ reason: SendFailure.Reason) -> Bool {
    switch reason {
    case .recipientRefused, .tooLarge, .takenBack, .fileMissing: true
    case .noAnswer, .temporary, .recipientRefusedForNow, .recipientLimit,
      .authenticationRejected, .permanent, .answerLost:
      false
    }
  }

  /// Saves a draft's content. With `releasingReturnedFile`, a returned message lets go of the
  /// message it was written as (its text and attachments are in the draft now); its reason is
  /// kept.
  ///
  /// - Throws: ``MailModel/OutgoingMailError/draftNotFound(_:)``; as
  ///   ``createDraft(_:for:at:)`` for the original message.
  public func updateDraft(
    _ id: DraftID, _ content: DraftContent, at date: Date, releasingReturnedFile: Bool = false
  ) async throws {
    try await writer.write { db in
      let account = try Self.draftAccount(id, db)
      try Self.checkOriginal(content.originalMessage, of: account, db)
      var arguments = StatementArguments(try Self.contentArguments(content, JSONEncoder()))
      arguments += [Rows.millis(date), id.rawValue]
      try db.execute(
        sql: """
          UPDATE draft SET kind = ?, originalMessageId = ?, inReplyTo = ?, referencesHeader = ?,
            toAddresses = ?, ccAddresses = ?, bccAddresses = ?, subject = ?, body = ?,
            updatedAt = ?
          WHERE id = ?
          """,
        arguments: arguments)
      if releasingReturnedFile {
        try db.execute(
          sql: "UPDATE draft SET returnedFileName = NULL, returnedFileSize = NULL WHERE id = ?",
          arguments: [id.rawValue])
      }
    }
  }

  /// Deletes a draft with its attachments (their files are let go). Does nothing for a draft
  /// that is not stored.
  public func deleteDraft(_ id: DraftID) async throws {
    try await writer.write { db in
      try db.execute(sql: "DELETE FROM draft WHERE id = ?", arguments: [id.rawValue])
    }
  }

  /// Adds a file to a draft as an attachment. Call it from the `record` of
  /// ``BodyStore/storeOutgoingFiles(_:of:record:)``, which made the file in the draft's
  /// account.
  ///
  /// - Throws: ``MailModel/OutgoingMailError/draftNotFound(_:)``;
  ///   ``MailModel/OutgoingMailError/outgoingFileOfAnotherAccount(name:)`` for a file written for
  ///   another account than the draft's.
  @discardableResult
  package func addDraftAttachment(
    _ file: OutgoingFile, name: String, mediaType: String, to draft: DraftID, at date: Date
  ) async throws -> DraftAttachmentID {
    try await writer.write { db in
      try Self.checkFile(file, of: try Self.draftAccount(draft, db))
      try db.execute(
        sql: """
          INSERT INTO draftAttachment (draftId, name, mediaType, fileName, fileSize)
          VALUES (?, ?, ?, ?, ?)
          """,
        arguments: [draft.rawValue, name, mediaType, file.name, file.size])
      let id = DraftAttachmentID(rawValue: db.lastInsertedRowID)
      try db.execute(
        sql: "UPDATE draft SET updatedAt = ? WHERE id = ?",
        arguments: [Rows.millis(date), draft.rawValue])
      return id
    }
  }

  /// Removes an attachment from its draft (its file is let go).
  ///
  /// - Throws: ``MailModel/OutgoingMailError/draftAttachmentNotFound(_:)``.
  public func removeDraftAttachment(_ id: DraftAttachmentID, at date: Date) async throws {
    try await writer.write { db in
      guard
        let draft = try Int64.fetchOne(
          db, sql: "SELECT draftId FROM draftAttachment WHERE id = ?", arguments: [id.rawValue])
      else { throw OutgoingMailError.draftAttachmentNotFound(id) }
      try db.execute(sql: "DELETE FROM draftAttachment WHERE id = ?", arguments: [id.rawValue])
      try db.execute(
        sql: "UPDATE draft SET updatedAt = ? WHERE id = ?", arguments: [Rows.millis(date), draft])
    }
  }

  /// The draft with this identifier, or `nil` when it is not stored.
  public func draft(_ id: DraftID) async throws -> Draft? {
    try await writer.read { db in try Self.drafts(db, where: "id = ?", [id.rawValue]).first }
  }

  /// The drafts of an account, the last saved first.
  public func drafts(of account: AccountID) async throws -> [Draft] {
    try await writer.read { db in try Self.drafts(of: account, db) }
  }

  /// Observes the drafts of an account, as ``drafts(of:)`` lists them: first the current list,
  /// then a new one after each committed change to it. Only the newest unread list is kept.
  public func observeDrafts(of account: AccountID)
    -> some AsyncSequence<[Draft], any Error> & Sendable
  {
    observeDrafts(of: account, scheduling: .task)
  }

  /// ``observeDrafts(of:)`` with a chosen scheduler, so that tests can tell when a value has
  /// been delivered.
  func observeDrafts(of account: AccountID, scheduling scheduler: some ValueObservationScheduler)
    -> StoreObservation<[Draft]>
  {
    observe(scheduling: scheduler) { db in try Self.drafts(of: account, db) }
  }

  // MARK: - Helpers

  /// Throws ``MailModel/OutgoingMailError/draftChanged(_:)`` unless the stored draft has the
  /// account, content, attachments and returned message of `expected`.
  static func checkUnchanged(_ id: DraftID, _ expected: Draft, _ db: Database) throws {
    guard let current = try drafts(db, where: "id = ?", [id.rawValue]).first else {
      throw OutgoingMailError.draftNotFound(id)
    }
    guard current.accountID == expected.accountID, current.content == expected.content,
      current.attachments == expected.attachments, current.returned == expected.returned
    else { throw OutgoingMailError.draftChanged(id) }
  }

  private static func insertAttachments(
    _ attachments: [NewDraftAttachment], of draft: DraftID, account: AccountID, _ db: Database
  ) throws {
    for attachment in attachments {
      try checkFile(attachment.file, of: account)
      try db.execute(
        sql: """
          INSERT INTO draftAttachment (draftId, name, mediaType, fileName, fileSize)
          VALUES (?, ?, ?, ?, ?)
          """,
        arguments: [
          draft.rawValue, attachment.name, attachment.mediaType, attachment.file.name,
          attachment.file.size,
        ])
    }
  }

  private static func draftAccount(_ id: DraftID, _ db: Database) throws -> AccountID {
    guard
      let text = try String.fetchOne(
        db, sql: "SELECT accountId FROM draft WHERE id = ?", arguments: [id.rawValue])
    else { throw OutgoingMailError.draftNotFound(id) }
    return try Rows.accountID(text)
  }

  /// The values of `kind` to `body`, in the order of the draft's columns.
  private static func contentArguments(_ content: DraftContent, _ encoder: JSONEncoder) throws
    -> [(any DatabaseValueConvertible)?]
  {
    [
      content.kind.rawValue, content.originalMessage?.rawValue, content.inReplyTo,
      try Rows.encodeJSON(content.references, encoder), try Rows.encodeJSON(content.to, encoder),
      try Rows.encodeJSON(content.cc, encoder), try Rows.encodeJSON(content.bcc, encoder),
      content.subject, content.text,
    ]
  }

  private static func drafts(of account: AccountID, _ db: Database) throws -> [Draft] {
    try drafts(db, where: "accountId = ?", [account.rawValue.uuidString])
  }

  private static func drafts(
    _ db: Database, where filter: String, _ arguments: StatementArguments
  ) throws -> [Draft] {
    let decoder = JSONDecoder()
    let rows = try Row.fetchAll(
      db, sql: "SELECT * FROM draft WHERE \(filter) ORDER BY updatedAt DESC, id DESC",
      arguments: arguments)
    // The attachments are read even without drafts: an observation of the drafts tracks what
    // its first read reads (``observe(scheduling:_:)``).
    var attachments: [Int64: [DraftAttachment]] = [:]
    for row in try Row.fetchAll(
      db,
      sql: """
        SELECT draftAttachment.*, draft.accountId FROM draftAttachment
        JOIN draft ON draft.id = draftAttachment.draftId
        WHERE draftId IN (SELECT id FROM draft WHERE \(filter))
        ORDER BY draftAttachment.id
        """,
      arguments: arguments)
    {
      attachments[row["draftId"], default: []].append(
        DraftAttachment(
          id: DraftAttachmentID(rawValue: row["id"]), name: row["name"],
          mediaType: row["mediaType"],
          file: try Rows.outgoingFile(row)))
    }
    return try rows.map { row in
      let kindText: String = row["kind"]
      guard let kind = DraftKind(rawValue: kindText) else {
        throw MailStoreError.corruptValue(column: "kind", value: kindText)
      }
      let content = DraftContent(
        kind: kind,
        originalMessage: (row["originalMessageId"] as Int64?).map(MessageID.init(rawValue:)),
        inReplyTo: row["inReplyTo"],
        references: try Rows.decodeJSON(row["referencesHeader"], decoder),
        to: try Rows.decodeJSON(row["toAddresses"], decoder),
        cc: try Rows.decodeJSON(row["ccAddresses"], decoder),
        bcc: try Rows.decodeJSON(row["bccAddresses"], decoder), subject: row["subject"],
        text: row["body"])
      var returned: ReturnedMessage?
      if let reason = try Rows.decodeFailure(row["returnReason"]),
        let returnedAt = row["returnedAt"] as Int64?
      {
        let fileName: String? = row["returnedFileName"]
        returned = ReturnedMessage(
          reason: reason, returnedAt: Rows.date(millis: returnedAt),
          file: try fileName.map {
            OutgoingFile(
              name: $0, size: row["returnedFileSize"], account: try Rows.accountID(row["accountId"])
            )
          },
          messageIDHeader: row["returnedMessageIdHeader"])
      }
      let id: Int64 = row["id"]
      let account = try Rows.accountID(row["accountId"])
      return Draft(
        id: DraftID(rawValue: id), accountID: account,
        content: content, attachments: attachments[id] ?? [],
        createdAt: Rows.date(millis: row["createdAt"]),
        updatedAt: Rows.date(millis: row["updatedAt"]), returned: returned)
    }
  }
}

/// An attachment to store with a draft: a file written for the draft's account, the name the
/// recipient sees, and its media type.
package struct NewDraftAttachment: Sendable {
  package var file: OutgoingFile
  package var name: String
  package var mediaType: String

  package init(file: OutgoingFile, name: String, mediaType: String) {
    self.file = file
    self.name = name
    self.mediaType = mediaType
  }
}
