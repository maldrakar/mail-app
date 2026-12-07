import Foundation
import GRDB
import MailModel

/// The outbox (0026): messages written for sending, per account, sent oldest first.
///
/// Each change of an entry's state is one call and one transaction (see
/// ``MailModel/OutboxState`` for the steps and the allowed transitions): it reads the entry,
/// checks that its state allows the change, and writes; on any failure nothing changed. The
/// message's files are created with ``BodyStore/storeOutgoingFiles(_:of:record:)``, whose
/// `record` queues the entry; a transition that lets go of a file (the entry sent, discarded or
/// returned) leaves it to ``BodyStore/collectOutgoingFiles(account:)``.
///
/// Failures that count towards the bound that returns a message
/// (``MailModel/SendFailure/countsTowardsBound``, temporary refusals the server answered):
/// ``MailModel/OutboxEntry/failureCount`` grows by one with each, and
/// ``MailModel/OutboxEntry/firstFailureAt`` is set by the first and kept by later ones. Failures
/// without an answer (being offline) and every other kind leave both unchanged. Both are
/// cleared when the user sends a message that may have been sent again (a fresh start), and go
/// with the entry when it leaves the outbox; a returned message sent again is a new entry.
extension MailDatabase {
  // MARK: - Reads

  /// The outbox of an account, oldest first: the order it is sent in.
  public func outbox(of account: AccountID) async throws -> [OutboxEntry] {
    try await writer.read { db in try Self.outboxEntries(of: account, db) }
  }

  /// Observes the outbox of an account, as ``outbox(of:)`` lists it: first the current list,
  /// then a new one after each committed change to it. Only the newest unread list is kept.
  public func observeOutbox(of account: AccountID)
    -> some AsyncSequence<[OutboxEntry], any Error> & Sendable
  {
    observeOutbox(of: account, scheduling: .task)
  }

  /// ``observeOutbox(of:)`` with a chosen scheduler, so that tests can tell when a value has
  /// been delivered.
  func observeOutbox(
    of account: AccountID, scheduling scheduler: some ValueObservationScheduler
  ) -> AsyncValueObservation<[OutboxEntry]> {
    observe(scheduling: scheduler) { db in try Self.outboxEntries(of: account, db) }
  }

  /// The outbox entry with this identifier, or `nil` when it left the outbox.
  public func outboxEntry(_ id: OutboxEntryID) async throws -> OutboxEntry? {
    try await writer.read { db in
      try Self.outboxEntries(db, where: "outboxEntry.id = ?", [id.rawValue]).first
    }
  }

  /// The entries of an account to try now, oldest first: queued ones, and waiting ones whose
  /// time has come (``MailModel/OutboxEntry/retryAfter`` not after `now`). A later entry is
  /// due while an earlier one waits. None while a rejected password holds the account's
  /// sending (``MailModel/OutboxEntry/accountHold``); never an attempt in flight, one that may
  /// have been sent, or a Sent copy waiting for its mailbox.
  package func dueOutboxEntries(of account: AccountID, at now: Date) async throws
    -> [OutboxEntry]
  {
    try await writer.read { db in
      try Self.outboxEntries(
        db,
        where: """
          outboxEntry.accountId = ? AND accountSending.holdReason IS NULL
            AND (outboxEntry.state = 'queued' OR (outboxEntry.state = 'waiting'
              AND (outboxEntry.retryAfter IS NULL OR outboxEntry.retryAfter <= ?)))
          """,
        [account.rawValue.uuidString, Rows.millis(now)])
    }
  }

  /// How many unsent messages an account's outbox holds (``MailModel/OutboxState/isUnsent``):
  /// removing the account needs the user's consent to discard them.
  public func unsentMailCount(of account: AccountID) async throws -> Int {
    try await writer.read { db in
      try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM outboxEntry WHERE accountId = ? AND state <> 'sentCopyWaiting'",
        arguments: [account.rawValue.uuidString]) ?? 0
    }
  }

  // MARK: - Transitions

  /// Queues a message for sending: ``MailModel/OutboxState/queued``, last in its account's
  /// outbox. Call it from the `record` of ``BodyStore/storeOutgoingFiles(_:of:record:)``, which
  /// made its files. With `draft`, the draft the message was written from is deleted in the same
  /// transaction (its attachments' files are let go: the message's file holds them).
  ///
  /// - Parameters:
  ///   - file: The message as it is sent (no Bcc header).
  ///   - sentCopyFile: The message for the Sent copy, when it differs (a Bcc header).
  ///   - expected: The draft as it was read to write the message: when the stored one differs
  ///     (its content, attachments or returned message; saved since by this process or another),
  ///     nothing is queued or deleted.
  /// - Throws: ``MailStoreError/accountNotFound(_:)``; ``MailStoreError/invalidAction(_:)`` for
  ///   a message without recipients, or a draft or original message of another account;
  ///   ``MailModel/OutgoingMailError/draftNotFound(_:)``;
  ///   ``MailModel/OutgoingMailError/draftChanged(_:)`` when the draft is not `expected` any more;
  ///   ``MailModel/OutgoingMailError/outgoingFileOfAnotherAccount(name:)`` for a file written
  ///   for another account.
  @discardableResult
  package func queueOutgoing(
    _ message: OutboxMessage, file: OutgoingFile, sentCopyFile: OutgoingFile? = nil,
    of account: AccountID, replacing draft: DraftID? = nil, expecting expected: Draft? = nil,
    at date: Date
  ) async throws -> OutboxEntryID {
    if let before = queueTestHook.withLock({ $0 }) { try await before() }
    let hook = outboxTestHook.withLock { $0 }
    let id = try await writer.write { db in
      let key = account.rawValue.uuidString
      try Self.checkAccount(account, db)
      for file in [file, sentCopyFile].compactMap(\.self) {
        try Self.checkFile(file, of: account)
      }
      guard !message.recipients.isEmpty else {
        throw MailStoreError.invalidAction("a message is sent to one recipient or more")
      }
      try Self.checkOriginal(message.originalMessage, of: account, db)
      if let draft {
        guard
          let owner = try String.fetchOne(
            db, sql: "SELECT accountId FROM draft WHERE id = ?", arguments: [draft.rawValue])
        else { throw OutgoingMailError.draftNotFound(draft) }
        guard owner == key else {
          throw MailStoreError.invalidAction("a draft is sent from its own account")
        }
        if let expected {
          try Self.checkUnchanged(draft, expected, db)
        }
        try db.execute(sql: "DELETE FROM draft WHERE id = ?", arguments: [draft.rawValue])
      }
      let encoder = JSONEncoder()
      let recipients = String(decoding: try encoder.encode(message.recipients), as: UTF8.self)
      try db.execute(
        sql: """
          INSERT INTO outboxEntry (accountId, state, fileName, fileSize, sentCopyFileName,
            sentCopyFileSize, kind, sender, recipients, requiresUtf8, messageIdHeader, inReplyTo,
            referencesHeader, subject, fromAddresses, toAddresses, ccAddresses, bccAddresses,
            sentDate, originalMessageId, queuedAt)
          VALUES (?, 'queued', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          key, file.name, file.size, sentCopyFile?.name, sentCopyFile?.size,
          message.kind.rawValue, message.sender, recipients, message.requiresUTF8,
          message.messageIDHeader, message.inReplyTo,
          try Rows.encodeJSON(message.references, encoder), message.subject,
          try Rows.encodeJSON(message.from, encoder), try Rows.encodeJSON(message.to, encoder),
          try Rows.encodeJSON(message.cc, encoder), try Rows.encodeJSON(message.bcc, encoder),
          Rows.millis(message.date), message.originalMessage?.rawValue, Rows.millis(date),
        ])
      let id = OutboxEntryID(rawValue: db.lastInsertedRowID)
      try hook?(.queue)
      return id
    }
    if let committed = outboxCommittedTestHook.withLock({ $0 }) { try await committed(.queue) }
    return id
  }

  /// Begins an attempt: ``MailModel/OutboxState/sending``, saved before anything that could
  /// deliver the message is written. Counts the attempt.
  package func beginAttempt(_ id: OutboxEntryID, at date: Date) async throws {
    try await transition(id, .beginAttempt, from: [.queued, .waiting]) { db, _ in
      try db.execute(
        sql: """
          UPDATE outboxEntry SET state = 'sending', attemptCount = attemptCount + 1,
            attemptStartedAt = ?
          WHERE id = ?
          """,
        arguments: [Rows.millis(date), id.rawValue])
    }
  }

  /// Saves that the end of data is about to be written: ``MailModel/OutboxState/awaitingAnswer``.
  /// From here on the server may have accepted the message. The sender writes the end of data
  /// only after this returned; when it throws (the entry was returned to the user meanwhile, or
  /// the store failed), the sender abandons the attempt without writing it.
  package func markEndOfData(_ id: OutboxEntryID) async throws {
    try await transition(id, .markEndOfData, from: [.sending]) { db, _ in
      try db.execute(
        sql: "UPDATE outboxEntry SET state = 'awaitingAnswer' WHERE id = ?",
        arguments: [id.rawValue])
    }
  }

  /// Records an attempt that failed and proved the message unsent:
  /// ``MailModel/OutboxState/waiting``, due again from `retryAfter` on (`nil`: at once), shown
  /// with `failure`. From ``MailModel/OutboxState/awaitingAnswer`` only when the server's answer
  /// to the end of data refused the message (``MailModel/SendFailure/refusesEndOfData``); any
  /// other failure there means the message may have been sent (``markMayHaveBeenSent(_:_:at:)``).
  ///
  /// A failure that counts towards the bound (``MailModel/SendFailure/countsTowardsBound``)
  /// adds one to ``MailModel/OutboxEntry/failureCount`` and sets
  /// ``MailModel/OutboxEntry/firstFailureAt`` when it is the first; any other leaves both
  /// unchanged. A rejected password (``MailModel/SendFailure/Reason/authenticationRejected``)
  /// also holds the account's sending (``SentSettings/hold``), in the same transaction, unless it
  /// is held already.
  ///
  /// - Throws: ``MailModel/OutgoingMailError/endOfDataNotRefused(_:_:)`` from
  ///   ``MailModel/OutboxState/awaitingAnswer`` with a failure that is no refusal of the end of
  ///   data.
  package func recordSendFailure(
    _ id: OutboxEntryID, _ failure: SendFailure, at date: Date, retryAfter: Date? = nil
  ) async throws {
    try await transition(id, .recordFailure, from: [.sending, .awaitingAnswer]) { db, row in
      try Self.checkEndOfDataRefused(id, row, failure)
      var count: Int = row["failureCount"]
      var first: Int64? = row["firstFailureAt"]
      if failure.countsTowardsBound {
        count += 1
        first = first ?? Rows.millis(date)
      }
      try db.execute(
        sql: """
          UPDATE outboxEntry SET state = 'waiting', failureCount = ?, firstFailureAt = ?,
            lastError = ?, lastErrorAt = ?, retryAfter = ?
          WHERE id = ?
          """,
        arguments: [
          count, first, try Rows.encodeFailure(failure), Rows.millis(date),
          retryAfter.map(Rows.millis), id.rawValue,
        ])
      if failure.reason == .authenticationRejected {
        try Self.hold(row["accountId"], failure, at: date, db)
      }
    }
  }

  /// Records that the answer to the end of data was lost: ``MailModel/OutboxState/mayHaveBeenSent``,
  /// never sent again by itself, shown with `failure` (by default, an answer lost).
  package func markMayHaveBeenSent(
    _ id: OutboxEntryID, _ failure: SendFailure? = nil, at date: Date
  ) async throws {
    try await transition(id, .markMayHaveBeenSent, from: [.awaitingAnswer]) { db, _ in
      try Self.setMayHaveBeenSent(id.rawValue, failure ?? Self.answerLost, at: date, db)
    }
  }

  /// Settles the attempts a crash interrupted in an account's outbox, in one transaction: an
  /// entry ``MailModel/OutboxState/sending`` was proven unsent and goes back to
  /// ``MailModel/OutboxState/queued`` (or ``MailModel/OutboxState/waiting``, due at once, when
  /// it has a last failure); one ``MailModel/OutboxState/awaitingAnswer`` may have been sent
  /// (``MailModel/OutboxState/mayHaveBeenSent``). For the sending process, before it sends from
  /// the account, when no attempt of its own is in flight.
  ///
  /// - Returns: The entries settled, oldest first.
  @discardableResult
  package func settleInterruptedSends(of account: AccountID, at date: Date) async throws
    -> [OutboxEntryID]
  {
    let hook = outboxTestHook.withLock { $0 }
    return try await writer.write { db in
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT id, state, lastError FROM outboxEntry
          WHERE accountId = ? AND state IN ('sending', 'awaitingAnswer') ORDER BY id
          """,
        arguments: [account.rawValue.uuidString])
      for row in rows {
        let id: Int64 = row["id"]
        if row["state"] as String == OutboxState.awaitingAnswer.rawValue {
          try Self.setMayHaveBeenSent(id, Self.answerLost, at: date, db)
        } else {
          try db.execute(
            sql: """
              UPDATE outboxEntry
              SET state = CASE WHEN lastError IS NULL THEN 'queued' ELSE 'waiting' END,
                retryAfter = NULL
              WHERE id = ?
              """,
            arguments: [id])
        }
      }
      if !rows.isEmpty { try hook?(.settleInterrupted) }
      return rows.map { OutboxEntryID(rawValue: $0["id"]) }
    }
  }

  /// The user sends again: a message that may have been sent goes back to
  /// ``MailModel/OutboxState/queued`` with its failures, attempts and the evidence of its Sent
  /// copy forgotten (a fresh start; the same file, so the same `Message-ID`); a waiting one stays
  /// ``MailModel/OutboxState/waiting``, due at once, its failures kept.
  public func sendAgain(_ id: OutboxEntryID) async throws {
    try await transition(id, .sendAgain, from: [.mayHaveBeenSent, .waiting]) { db, row in
      if row["state"] as String == OutboxState.waiting.rawValue {
        try db.execute(
          sql: "UPDATE outboxEntry SET retryAfter = NULL WHERE id = ?", arguments: [id.rawValue])
      } else {
        try db.execute(
          sql: """
            UPDATE outboxEntry SET state = 'queued', attemptCount = 0, attemptStartedAt = NULL,
              failureCount = 0, firstFailureAt = NULL, lastError = NULL, lastErrorAt = NULL,
              retryAfter = NULL, sentCopyCheckedAt = NULL, sentCopyFoundAt = NULL,
              sentCopyMessageId = NULL
            WHERE id = ?
            """,
          arguments: [id.rawValue])
      }
    }
  }

  /// Records that the server accepted the message (from ``MailModel/OutboxState/awaitingAnswer``),
  /// or that the user marked one that may have been sent as sent, and files its Sent copy as
  /// `copy` says, in one transaction:
  /// - ``MailModel/SentCopyDisposition/append(to:)``: a message row in that mailbox (one of the
  ///   account's), without a UID, seen, received at `date`, whose body is the Sent copy's file;
  ///   and an append operation queued for it (``PendingOperation/Kind/append``). The entry
  ///   leaves the outbox.
  /// - ``MailModel/SentCopyDisposition/waitForMailbox``: the entry stays as
  ///   ``MailModel/OutboxState/sentCopyWaiting`` until ``fileSentCopy(_:as:)``.
  /// - ``MailModel/SentCopyDisposition/none``: the entry leaves the outbox.
  ///
  /// - Returns: The Sent copy's message, for an append.
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)``; ``MailStoreError/invalidAction(_:)``
  ///   for another account's mailbox.
  @discardableResult
  package func recordSent(_ id: OutboxEntryID, at date: Date, copy: SentCopyDisposition)
    async throws -> MessageID?
  {
    try await recordSent(id, from: [.awaitingAnswer, .mayHaveBeenSent], at: date, copy: copy)
  }

  /// The user marks a message that may have been sent as sent (it arrived): as
  /// ``recordSent(_:at:copy:)``, from ``MailModel/OutboxState/mayHaveBeenSent`` only, checked in
  /// the transaction. Never while an attempt is in flight (``MailModel/OutboxState/sending``,
  /// ``MailModel/OutboxState/awaitingAnswer``): that attempt's own answer decides.
  @discardableResult
  package func markAsSent(_ id: OutboxEntryID, at date: Date, copy: SentCopyDisposition)
    async throws -> MessageID?
  {
    try await recordSent(id, from: [.mayHaveBeenSent], at: date, copy: copy)
  }

  /// Whether this process recorded the outbox entry as sent (``recordSent(_:at:copy:)``,
  /// ``markAsSent(_:at:copy:)``): for telling a message sent here from one that left the outbox
  /// otherwise (discarded, or sent by another process).
  package func wasSentInThisProcess(_ id: OutboxEntryID) -> Bool {
    entriesSentHere.withLock { $0.contains(id.rawValue) }
  }

  private func recordSent(
    _ id: OutboxEntryID, from allowed: Set<OutboxState>, at date: Date,
    copy: SentCopyDisposition
  ) async throws -> MessageID? {
    let message = try await transition(id, .recordSent, from: allowed) { db, row in
      if copy == .waitForMailbox {
        try db.execute(
          sql: """
            UPDATE outboxEntry SET state = 'sentCopyWaiting', sentAt = ?, retryAfter = NULL
            WHERE id = ?
            """,
          arguments: [Rows.millis(date), id.rawValue])
        return MessageID?.none
      }
      return try Self.fileCopy(row, copy, acceptedAt: date, db)
    }
    entriesSentHere.withLock { _ = $0.insert(id.rawValue) }
    return message
  }

  /// Files the Sent copy of a sent message that waited for a Sent mailbox
  /// (``MailModel/OutboxState/sentCopyWaiting``), as ``recordSent(_:at:copy:)`` does, received
  /// when the server accepted it. The entry leaves the outbox.
  ///
  /// - Throws: ``MailStoreError/invalidAction(_:)`` for
  ///   ``MailModel/SentCopyDisposition/waitForMailbox``; otherwise as ``recordSent(_:at:copy:)``.
  @discardableResult
  package func fileSentCopy(_ id: OutboxEntryID, as copy: SentCopyDisposition) async throws
    -> MessageID?
  {
    try await transition(id, .fileSentCopy, from: [.sentCopyWaiting]) { db, row in
      guard copy != .waitForMailbox, let sentAt = row["sentAt"] as Int64? else {
        throw MailStoreError.invalidAction(
          "a waiting Sent copy is filed in a mailbox or not at all")
      }
      return try Self.fileCopy(row, copy, acceptedAt: Rows.date(millis: sentAt), db)
    }
  }

  /// Returns a message to the user as a draft, with why, in one transaction: the draft takes
  /// its header fields, and keeps the message as it was written (the Sent copy's file, which has
  /// the Bcc header, else the sent one) as ``MailModel/ReturnedMessage/file``; the entry leaves
  /// the outbox. The draft's text is empty and it has no attachments until the caller reads them
  /// from that file. From ``MailModel/OutboxState/awaitingAnswer`` only when the server's answer
  /// to the end of data refused the message (``MailModel/SendFailure/refusesEndOfData``); from
  /// ``MailModel/OutboxState/sending``, the attempt in flight then fails at
  /// ``markEndOfData(_:)`` and is abandoned.
  ///
  /// - Returns: The new draft.
  /// - Throws: ``MailModel/OutgoingMailError/endOfDataNotRefused(_:_:)`` from
  ///   ``MailModel/OutboxState/awaitingAnswer`` with a reason that is no refusal of the end of
  ///   data.
  @discardableResult
  public func returnToDrafts(_ id: OutboxEntryID, reason: SendFailure, at date: Date)
    async throws -> DraftID
  {
    let draft = try await transition(
      id, .returnToDrafts, from: [.queued, .waiting, .sending, .awaitingAnswer]
    ) { db, row in
      try Self.checkEndOfDataRefused(id, row, reason)
      return try Self.returnedDraft(id, row, reason, at: date, db)
    }
    entriesReturnedHere.withLock { $0[id.rawValue] = draft }
    return draft
  }

  /// The user takes a message back from the outbox before it was sent: as
  /// ``returnToDrafts(_:reason:at:)``, with ``MailModel/SendFailure/Reason/takenBack`` for
  /// reason, from ``MailModel/OutboxState/queued``, ``MailModel/OutboxState/waiting`` or
  /// ``MailModel/OutboxState/sending`` only, checked in the transaction. From
  /// ``MailModel/OutboxState/sending`` the attempt in flight then fails at
  /// ``markEndOfData(_:)``, before its end of data is written: the message is not sent. Never
  /// from ``MailModel/OutboxState/awaitingAnswer`` (the end of data may be out: the server may
  /// accept it) nor ``MailModel/OutboxState/mayHaveBeenSent`` (it may have arrived).
  ///
  /// - Returns: The new draft.
  /// - Throws: ``MailModel/OutgoingMailError/transitionNotAllowed(_:from:_:)`` in any other
  ///   state; nothing changed.
  @discardableResult
  public func takeBackToDrafts(_ id: OutboxEntryID, at date: Date) async throws -> DraftID {
    let draft = try await transition(id, .returnToDrafts, from: [.queued, .waiting, .sending]) {
      db, row in
      try Self.returnedDraft(id, row, Self.takenBack, at: date, db)
    }
    entriesReturnedHere.withLock { $0[id.rawValue] = draft }
    return draft
  }

  /// The draft this process returned the outbox entry as (``returnToDrafts(_:reason:at:)``,
  /// ``takeBackToDrafts(_:at:)``), by the entry itself: for telling what became of an entry
  /// that left the outbox. `nil` when this process did not return it.
  package func draftReturnedInThisProcess(_ id: OutboxEntryID) -> DraftID? {
    entriesReturnedHere.withLock { $0[id.rawValue] }
  }

  static let takenBack = SendFailure(
    reason: .takenBack, message: "Taken back from the outbox before it was sent.")

  /// Makes the draft a returned entry becomes, and deletes the entry.
  private static func returnedDraft(
    _ id: OutboxEntryID, _ row: Row, _ reason: SendFailure, at date: Date, _ db: Database
  ) throws -> DraftID {
    let fileName: String = row["sentCopyFileName"] ?? row["fileName"]
    let fileSize: Int64 = row["sentCopyFileSize"] ?? row["fileSize"]
    try db.execute(
      sql: """
        INSERT INTO draft (accountId, kind, originalMessageId, inReplyTo, referencesHeader,
          toAddresses, ccAddresses, bccAddresses, subject, body, createdAt, updatedAt,
          returnReason, returnedAt, returnedFileName, returnedFileSize, returnedMessageIdHeader)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, '', ?, ?, ?, ?, ?, ?, ?)
        """,
      arguments: [
        row["accountId"] as String, row["kind"] as String, row["originalMessageId"] as Int64?,
        row["inReplyTo"] as String?, row["referencesHeader"] as String?,
        row["toAddresses"] as String?, row["ccAddresses"] as String?,
        row["bccAddresses"] as String?, row["subject"] as String?, Rows.millis(date),
        Rows.millis(date), try Rows.encodeFailure(reason), Rows.millis(date), fileName,
        fileSize, row["messageIdHeader"] as String,
      ])
    let draft = DraftID(rawValue: db.lastInsertedRowID)
    try db.execute(sql: "DELETE FROM outboxEntry WHERE id = ?", arguments: [id.rawValue])
    return draft
  }

  /// The user discards a message from the outbox: it leaves it, unsent. Not while an attempt
  /// is in flight (``MailModel/OutboxState/sending``, ``MailModel/OutboxState/awaitingAnswer``),
  /// checked in the transaction; from ``MailModel/OutboxState/queued`` or
  /// ``MailModel/OutboxState/waiting`` an attempt about to begin then finds no entry and sends
  /// nothing. Its files are let go.
  public func discardOutboxEntry(_ id: OutboxEntryID) async throws {
    try await transition(
      id, .discard, from: [.queued, .waiting, .mayHaveBeenSent, .sentCopyWaiting]
    ) { db, _ in
      try db.execute(sql: "DELETE FROM outboxEntry WHERE id = ?", arguments: [id.rawValue])
    }
  }

  // MARK: - Evidence

  /// Looks in an account's Sent mailbox for the copies of its messages that may have been sent
  /// (0026), as a sync of that mailbox that began at `syncStart` stored it, and records what it
  /// found with each (``MailModel/OutboxEntry/sentCopyEvidence``), in one transaction. For the
  /// syncing process, right after that sync, for an account whose provider files sent mail
  /// itself.
  ///
  /// For each entry ``MailModel/OutboxState/mayHaveBeenSent`` of `account` whose copy was not
  /// found yet: a message of `mailbox` that the server holds (it has a UID) with the entry's
  /// `Message-ID` (the match a Sent copy's append is proven by) is recorded as found, with that
  /// sync's start; with none, the entry is recorded as not found at that start, but only when it
  /// may have been sent since before the sync began (else that sync proves nothing about it, and
  /// it stays as it was), and when `mailbox` holds no message stored without its `Message-ID`
  /// (a header too large to fetch, stored with minimal detail) that arrived since a day before
  /// the entry was queued: such a message may be its copy, so whether there is one is not known,
  /// and nothing is recorded. Nothing else of the entry changes: never its state, its attempts,
  /// its failures or its files. Nothing is looked for when the account has no such entry. The
  /// copies of every entry are looked for at once (one query per 500 entries), so a look reads
  /// the Sent mailbox's rows once, however many entries it is for.
  ///
  /// - Returns: The entries whose evidence changed, oldest first.
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)``; ``MailStoreError/invalidAction(_:)``
  ///   for another account's mailbox.
  @discardableResult
  package func recordSentCopyLook(
    of account: AccountID, in mailbox: MailboxID, syncStartedAt syncStart: Date
  ) async throws -> [OutboxEntryID] {
    try await writer.write { db in
      let key = account.rawValue.uuidString
      let entries = try Row.fetchAll(
        db,
        sql: """
          SELECT id, messageIdHeader, queuedAt, lastErrorAt, sentCopyCheckedAt FROM outboxEntry
          WHERE accountId = ? AND state = 'mayHaveBeenSent' AND sentCopyFoundAt IS NULL
          ORDER BY id
          """,
        arguments: [key])
      guard !entries.isEmpty else { return [] }
      guard
        let owner = try String.fetchOne(
          db, sql: "SELECT accountId FROM mailbox WHERE id = ?", arguments: [mailbox.rawValue])
      else { throw MailStoreError.mailboxNotFound(mailbox) }
      guard owner == key else {
        throw MailStoreError.invalidAction("a Sent copy is looked for in its own account")
      }
      let start = Rows.millis(syncStart)
      let copies = try Self.firstCopies(
        of: entries.map { $0["messageIdHeader"] as String }, in: mailbox, db)
      // The newest message stored without its Message-ID that may be one of these entries' copy.
      let earliest = entries.map { $0["queuedAt"] as Int64 }.min() ?? start
      let headerless = try Int64.fetchOne(
        db,
        sql: """
          SELECT MAX(receivedDate) FROM message
          WHERE mailboxId = ? AND uid IS NOT NULL AND messageIdHeader IS NULL
            AND receivedDate >= ?
          """,
        arguments: [mailbox.rawValue, earliest - Self.headerlessCopyMargin])
      var changed: [OutboxEntryID] = []
      for entry in entries {
        let id: Int64 = entry["id"]
        let header: String = entry["messageIdHeader"]
        if let copy = copies[header] {
          try db.execute(
            sql: """
              UPDATE outboxEntry
              SET sentCopyCheckedAt = ?, sentCopyFoundAt = ?, sentCopyMessageId = ?
              WHERE id = ?
              """,
            arguments: [start, start, copy, id])
        } else {
          // A sync that began before the message may have been sent says nothing about it.
          guard let since = entry["lastErrorAt"] as Int64?, since <= start else { continue }
          // A message stored without its Message-ID may be its copy: not known.
          let queuedAt: Int64 = entry["queuedAt"]
          if let headerless, headerless >= queuedAt - Self.headerlessCopyMargin {
            continue
          }
          if let checked = entry["sentCopyCheckedAt"] as Int64?, checked >= start { continue }
          try db.execute(
            sql: "UPDATE outboxEntry SET sentCopyCheckedAt = ? WHERE id = ?",
            arguments: [start, id])
        }
        changed.append(OutboxEntryID(rawValue: id))
      }
      return changed
    }
  }

  /// How long before an entry was queued a message of Sent stored without its `Message-ID` may
  /// have arrived and still be its copy (``recordSentCopyLook(of:in:syncStartedAt:)``): the
  /// server's clock may be behind this device's. In milliseconds.
  static let headerlessCopyMargin: Int64 = 24 * 3600 * 1000

  /// The first message (the lowest UID) of `mailbox` that the server holds with each of
  /// `headers` as its `Message-ID`, by header; an empty header matches nothing. One query per
  /// 500 headers.
  private static func firstCopies(
    of headers: [String], in mailbox: MailboxID, _ db: Database
  ) throws -> [String: Int64] {
    let wanted = Array(Set(headers.filter { !$0.isEmpty })).sorted()
    var copies: [String: Int64] = [:]
    for chunkStart in stride(from: 0, to: wanted.count, by: 500) {
      let chunk = Array(wanted[chunkStart..<min(chunkStart + 500, wanted.count)])
      let list = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
      var arguments: StatementArguments = [mailbox.rawValue]
      arguments += StatementArguments(chunk)
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT id, messageIdHeader FROM message
          WHERE mailboxId = ? AND uid IS NOT NULL AND messageIdHeader IN (\(list))
          ORDER BY uid
          """,
        arguments: arguments)
      for row in rows {
        let header: String = row["messageIdHeader"]
        if copies[header] == nil { copies[header] = row["id"] }
      }
    }
    return copies
  }

  // MARK: - Files

  /// Which of these outgoing file names a row names (an outbox entry, a draft, a draft's
  /// attachment, a Sent copy), in any account.
  package func referencedOutgoingFiles(_ names: [String]) async throws -> Set<String> {
    try await writer.read { db in
      var named: Set<String> = []
      for start in stride(from: 0, to: names.count, by: 100) {
        let chunk = Array(names[start..<min(start + 100, names.count)])
        let list = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
        let arguments = StatementArguments(Array(repeating: chunk, count: 5).flatMap { $0 })
        named.formUnion(
          try String.fetchAll(
            db,
            sql: """
              SELECT fileName FROM outboxEntry WHERE fileName IN (\(list))
              UNION SELECT sentCopyFileName FROM outboxEntry WHERE sentCopyFileName IN (\(list))
              UNION SELECT returnedFileName FROM draft WHERE returnedFileName IN (\(list))
              UNION SELECT fileName FROM draftAttachment WHERE fileName IN (\(list))
              UNION SELECT fileName FROM sentCopy WHERE fileName IN (\(list))
              """,
            arguments: arguments))
      }
      return named
    }
  }

  /// Every outgoing file the rows of an account name.
  package func outgoingFileNames(of account: AccountID) async throws -> Set<String> {
    try await writer.read { db in
      Set(
        try String.fetchAll(
          db,
          sql: """
            SELECT fileName FROM outboxEntry WHERE accountId = :account
            UNION SELECT sentCopyFileName FROM outboxEntry
              WHERE accountId = :account AND sentCopyFileName IS NOT NULL
            UNION SELECT returnedFileName FROM draft
              WHERE accountId = :account AND returnedFileName IS NOT NULL
            UNION SELECT draftAttachment.fileName FROM draftAttachment
              JOIN draft ON draft.id = draftAttachment.draftId WHERE draft.accountId = :account
            UNION SELECT fileName FROM sentCopy WHERE accountId = :account
            """,
          arguments: ["account": account.rawValue.uuidString]))
    }
  }

  // MARK: - Helpers

  /// Runs one transition in one transaction: reads the entry, checks that its state is one of
  /// `allowed`, applies `change`, and calls the test hook last.
  private func transition<T: Sendable>(
    _ id: OutboxEntryID, _ transition: OutboxTransition, from allowed: Set<OutboxState>,
    _ change: @escaping @Sendable (Database, Row) throws -> T
  ) async throws -> T {
    let hook = outboxTestHook.withLock { $0 }
    let result = try await writer.write { db in
      guard
        let row = try Row.fetchOne(
          db, sql: "SELECT * FROM outboxEntry WHERE id = ?", arguments: [id.rawValue])
      else { throw OutgoingMailError.outboxEntryNotFound(id) }
      let state = try Self.outboxState(row["state"])
      guard allowed.contains(state) else {
        throw OutgoingMailError.transitionNotAllowed(id, from: state, transition)
      }
      let result = try change(db, row)
      try hook?(transition)
      return result
    }
    if let committed = outboxCommittedTestHook.withLock({ $0 }) { try await committed(transition) }
    return result
  }

  /// From ``MailModel/OutboxState/awaitingAnswer``, only a refusal of the end of data proves
  /// the message unsent.
  private static func checkEndOfDataRefused(
    _ id: OutboxEntryID, _ row: Row, _ failure: SendFailure
  ) throws {
    guard row["state"] as String != OutboxState.awaitingAnswer.rawValue || failure.refusesEndOfData
    else { throw OutgoingMailError.endOfDataNotRefused(id, failure.reason) }
  }

  /// Checks that a file was written for `account`.
  static func checkFile(_ file: OutgoingFile, of account: AccountID) throws {
    guard file.account == account else {
      throw OutgoingMailError.outgoingFileOfAnotherAccount(name: file.name)
    }
  }

  static let answerLost = SendFailure(
    reason: .answerLost,
    message: "The connection ended before the server answered: the message may have been sent.")

  private static func setMayHaveBeenSent(
    _ id: Int64, _ failure: SendFailure, at date: Date, _ db: Database
  ) throws {
    try db.execute(
      sql: """
        UPDATE outboxEntry SET state = 'mayHaveBeenSent', lastError = ?, lastErrorAt = ?,
          retryAfter = NULL
        WHERE id = ?
        """,
      arguments: [try Rows.encodeFailure(failure), Rows.millis(date), id])
  }

  /// Files an accepted message's Sent copy (not ``MailModel/SentCopyDisposition/waitForMailbox``)
  /// and deletes its entry.
  private static func fileCopy(
    _ row: Row, _ copy: SentCopyDisposition, acceptedAt date: Date, _ db: Database
  ) throws -> MessageID? {
    let entry: Int64 = row["id"]
    var stored: MessageID?
    if case .append(let mailbox) = copy {
      let account: String = row["accountId"]
      guard
        let owner = try String.fetchOne(
          db, sql: "SELECT accountId FROM mailbox WHERE id = ?", arguments: [mailbox.rawValue])
      else { throw MailStoreError.mailboxNotFound(mailbox) }
      guard owner == account else {
        throw MailStoreError.invalidAction("a Sent copy is filed in its own account")
      }
      let fileName: String = row["sentCopyFileName"] ?? row["fileName"]
      let fileSize: Int64 = row["sentCopyFileSize"] ?? row["fileSize"]
      try db.execute(
        sql: """
          INSERT INTO sentCopy (accountId, fileName, fileSize, messageIdHeader, inReplyTo,
            referencesHeader, subject, fromAddresses, toAddresses, ccAddresses, bccAddresses,
            sentDate, sentAt)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          account, fileName, fileSize, row["messageIdHeader"] as String,
          row["inReplyTo"] as String?, row["referencesHeader"] as String?,
          row["subject"] as String?, row["fromAddresses"] as String?,
          row["toAddresses"] as String?, row["ccAddresses"] as String?,
          row["bccAddresses"] as String?, row["sentDate"] as Int64, Rows.millis(date),
        ])
      let (message, _) = try storeCopyMessage(
        db.lastInsertedRowID, in: mailbox.rawValue, account, db)
      stored = MessageID(rawValue: message)
    }
    try db.execute(sql: "DELETE FROM outboxEntry WHERE id = ?", arguments: [entry])
    return stored
  }

  static func checkAccount(_ account: AccountID, _ db: Database) throws {
    guard
      try Bool.fetchOne(
        db, sql: "SELECT EXISTS (SELECT 1 FROM account WHERE id = ?)",
        arguments: [account.rawValue.uuidString]) == true
    else { throw MailStoreError.accountNotFound(account) }
  }

  /// Checks that a message replied to or forwarded is stored in `account`.
  static func checkOriginal(_ original: MessageID?, of account: AccountID, _ db: Database) throws {
    guard let original else { return }
    guard
      let owner = try String.fetchOne(
        db,
        sql: """
          SELECT mailbox.accountId FROM message JOIN mailbox ON mailbox.id = message.mailboxId
          WHERE message.id = ?
          """,
        arguments: [original.rawValue])
    else { throw MailStoreError.messageNotFound(original) }
    guard owner == account.rawValue.uuidString else {
      throw MailStoreError.invalidAction("a reply or forward is written in its original's account")
    }
  }

  static func outboxState(_ text: String) throws -> OutboxState {
    guard let state = OutboxState(rawValue: text) else {
      throw MailStoreError.corruptValue(column: "state", value: text)
    }
    return state
  }

  static func outboxEntries(of account: AccountID, _ db: Database) throws -> [OutboxEntry] {
    try outboxEntries(db, where: "outboxEntry.accountId = ?", [account.rawValue.uuidString])
  }

  static func outboxEntries(
    _ db: Database, where filter: String, _ arguments: StatementArguments
  ) throws -> [OutboxEntry] {
    let decoder = JSONDecoder()
    return try Row.fetchAll(
      db,
      sql: """
        SELECT outboxEntry.*, accountSending.holdReason, accountSending.holdSince
        FROM outboxEntry
        LEFT JOIN accountSending ON accountSending.accountId = outboxEntry.accountId
        WHERE \(filter)
        ORDER BY outboxEntry.id
        """,
      arguments: arguments
    ).map { row in
      let kindText: String = row["kind"]
      guard let kind = DraftKind(rawValue: kindText) else {
        throw MailStoreError.corruptValue(column: "kind", value: kindText)
      }
      let recipients: [String] = try Rows.decodeJSON(row["recipients"], decoder)
      let message = OutboxMessage(
        kind: kind, sender: row["sender"], recipients: recipients,
        requiresUTF8: row["requiresUtf8"], messageIDHeader: row["messageIdHeader"],
        date: Rows.date(millis: row["sentDate"]),
        from: try Rows.decodeJSON(row["fromAddresses"], decoder),
        to: try Rows.decodeJSON(row["toAddresses"], decoder),
        cc: try Rows.decodeJSON(row["ccAddresses"], decoder),
        bcc: try Rows.decodeJSON(row["bccAddresses"], decoder), subject: row["subject"],
        inReplyTo: row["inReplyTo"],
        references: try Rows.decodeJSON(row["referencesHeader"], decoder),
        originalMessage: (row["originalMessageId"] as Int64?).map(MessageID.init(rawValue:)))
      let sentCopyName: String? = row["sentCopyFileName"]
      return OutboxEntry(
        id: OutboxEntryID(rawValue: row["id"]), accountID: try Rows.accountID(row["accountId"]),
        state: try outboxState(row["state"]), message: message,
        file: try Rows.outgoingFile(row),
        sentCopyFile: try sentCopyName.map {
          OutgoingFile(
            name: $0, size: row["sentCopyFileSize"], account: try Rows.accountID(row["accountId"]))
        },
        queuedAt: Rows.date(millis: row["queuedAt"]), attemptCount: row["attemptCount"],
        attemptStartedAt: Rows.optionalDate(row["attemptStartedAt"]),
        failureCount: row["failureCount"],
        firstFailureAt: Rows.optionalDate(row["firstFailureAt"]),
        lastError: try Rows.decodeFailure(row["lastError"]),
        lastErrorAt: Rows.optionalDate(row["lastErrorAt"]),
        retryAfter: Rows.optionalDate(row["retryAfter"]),
        sentAt: Rows.optionalDate(row["sentAt"]), accountHold: try Rows.hold(row),
        sentCopyEvidence: Rows.sentCopyEvidence(row))
    }
  }
}

extension Rows {
  static func optionalDate(_ millis: Int64?) -> Date? {
    millis.map { date(millis: $0) }
  }

  /// The evidence of an outbox entry's Sent copy (`sentCopyCheckedAt`, `sentCopyFoundAt`,
  /// `sentCopyMessageId`), if a look was made.
  static func sentCopyEvidence(_ row: Row) -> SentCopyEvidence? {
    if let found = row["sentCopyFoundAt"] as Int64? {
      return .found(
        foundAt: date(millis: found),
        message: (row["sentCopyMessageId"] as Int64?).map(MessageID.init(rawValue:)))
    }
    return (row["sentCopyCheckedAt"] as Int64?).map { .notFound(checkedAt: date(millis: $0)) }
  }

  static func encodeFailure(_ failure: SendFailure) throws -> String {
    String(decoding: try JSONEncoder().encode(failure), as: UTF8.self)
  }

  /// A stored failure (an outbox entry's last error, a draft's return reason, an account's
  /// hold). A reason this build does not know (written by a later build, which may add
  /// reasons) is read as ``MailModel/SendFailure/Reason/permanent``, "any other refusal", with
  /// the stored message, address and limits: reading the outbox, the drafts or the Sent
  /// settings never fails for it. The stored value is not changed.
  ///
  /// - Throws: ``MailStoreError/corruptValue(column:value:)`` for a value that is not a stored
  ///   failure.
  static func decodeFailure(_ text: String?) throws -> SendFailure? {
    guard let text else { return nil }
    do {
      let stored = try JSONDecoder().decode(StoredFailure.self, from: Data(text.utf8))
      return SendFailure(
        reason: SendFailure.Reason(rawValue: stored.reason) ?? .permanent,
        message: stored.message, address: stored.address,
        acceptedRecipients: stored.acceptedRecipients, limit: stored.limit)
    } catch {
      throw MailStoreError.corruptValue(column: "failure", value: text)
    }
  }

  /// A ``MailModel/SendFailure`` as ``encodeFailure(_:)`` stores it, its reason as stored.
  private struct StoredFailure: Decodable {
    var reason: String
    var message: String
    var address: String?
    var acceptedRecipients: Int?
    var limit: Int64?
  }

  /// The hold of a row with `holdReason` and `holdSince`.
  static func hold(_ row: Row) throws -> SendingHold? {
    guard let failure = try decodeFailure(row["holdReason"]),
      let since = row["holdSince"] as Int64?
    else { return nil }
    return SendingHold(failure: failure, since: date(millis: since))
  }
}
