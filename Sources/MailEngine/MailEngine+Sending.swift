import Foundation
import MailContent
import MailModel
import MailStore
import MailSync

/// Why a message could not be composed or queued.
public enum ComposeError: Error, Hashable, Sendable, CustomStringConvertible {
  /// The message has no recipient (To, Cc and Bcc are all empty): a reply whose original had
  /// no sender that can be written, say. Nothing was queued; the draft is kept.
  case noRecipients
  /// The message, as written, is larger than the account's outgoing server accepts (the limit
  /// it announced, ``MailModel/SentSettings/outgoingSizeLimit``). Nothing was queued; the draft
  /// is kept. Both in bytes.
  case tooLarge(size: Int64, limit: Int64)
  /// The engine was made without a bodies directory, where outgoing files are kept.
  case noMessageStorage
  /// The path given as an attachment is not a readable regular file.
  case attachmentNotAFile(path: String)
  /// The message the outbox returned could not be read from its file.
  case returnedMessageUnreadable(DraftID)

  public var description: String {
    switch self {
    case .noRecipients:
      "The message has no recipient: add one to To, Cc or Bcc."
    case .tooLarge(let size, let limit):
      "The message is \(Self.size(size)), more than the \(Self.size(limit)) the account's "
        + "outgoing server accepts."
    case .noMessageStorage:
      "Messages cannot be written: the engine has no directory for message files."
    case .attachmentNotAFile(let path):
      "Cannot attach \(path): it is not a readable file."
    case .returnedMessageUnreadable:
      "The returned message cannot be read from this device."
    }
  }

  /// A size in bytes, with its value in megabytes or kilobytes for a reader.
  static func size(_ bytes: Int64) -> String {
    let megabyte = 1_048_576.0
    let value = Double(bytes)
    let rounded: String
    if value >= megabyte {
      rounded = String(format: "%.1f MB", value / megabyte)
    } else if bytes >= 1_024 {
      rounded = String(format: "%.1f KB", value / 1_024)
    } else {
      return "\(bytes) bytes"
    }
    return "\(rounded) (\(bytes) bytes)"
  }
}

/// What became of a message right after it was queued (or sent again).
public enum SendOutcome: Hashable, Sendable {
  /// The server accepted it (recorded by this engine's store). Its Sent copy follows the
  /// account's mode (``MailEngine/sentCopyMode(of:)``); see the Sent copies kept on this device
  /// for one that could not be filed.
  case sent
  /// It came back as a draft, with why (``MailModel/Draft/returned``): an address the server
  /// refused (``MailModel/SendFailure/address``), the recipient limit, a permanent refusal, or
  /// the user took it back meanwhile (``MailModel/SendFailure/Reason/takenBack``).
  case returned(Draft)
  /// It is in the outbox, not sent yet. The entry tells which case it is:
  ///
  /// - Queued for its first attempt (or one about to begin): ``MailModel/OutboxEntry/state``
  ///   is ``MailModel/OutboxState/queued``, with no ``MailModel/OutboxEntry/lastError``; in a
  ///   process that syncs the account, its sync sends it now.
  /// - Waiting for its next attempt after a failure: ``MailModel/OutboxState/waiting``, with
  ///   ``MailModel/OutboxEntry/lastError`` (why) and ``MailModel/OutboxEntry/retryAfter``
  ///   (when it is tried again by itself).
  /// - Held with the account's sending until the user acts (a rejected password, say):
  ///   ``MailModel/OutboxEntry/accountHold`` is set, whatever the state (``MailModel/SendingHold``
  ///   says why); ``MailEngine/retrySending(of:)`` releases it.
  /// - May have been sent: ``MailModel/OutboxState/mayHaveBeenSent``, with the failure in
  ///   ``MailModel/OutboxEntry/lastError``; never sent again or returned by itself: it waits
  ///   for ``MailEngine/sendAgain(_:)``, ``MailEngine/markAsSent(_:)`` or
  ///   ``MailEngine/discardFromOutbox(_:)``.
  /// - Being sent by another caller's attempt: ``MailModel/OutboxState/sending`` or
  ///   ``MailModel/OutboxState/awaitingAnswer``; observe ``MailEngine/outboxUpdates(of:)``.
  case inOutbox(OutboxEntry)
  /// Queued only: another process (or another engine of this process) holds the data
  /// directory's lock, so this one may not send. A process that syncs the account sends it
  /// with its next look at the outbox; otherwise the next send or sync of the store does.
  case leftForSyncingProcess(OutboxEntry)
  /// It left the outbox, but not through this engine's store recording it sent nor as a
  /// returned draft: another caller discarded it meanwhile (``MailEngine/discardFromOutbox(_:)``),
  /// or another process sent it (or, for ``MailEngine/sendOutcome(of:)``, returned it). Whether
  /// it was sent cannot be told here; the account's Sent
  /// mailbox shows it if it was (``SendResult/messageID``).
  case noLongerInOutbox
}

/// A message queued (or sent again), and what became of it.
public struct SendResult: Hashable, Sendable {
  /// Its entry in the outbox (gone from it once sent or returned).
  public var entry: OutboxEntryID
  /// Its Message-ID, as its header holds it (with the angle brackets): how it is found in the
  /// Sent mailbox and in replies, whatever the outcome.
  public var messageID: String
  /// What became of it.
  public var outcome: SendOutcome

  /// Creates a value.
  public init(entry: OutboxEntryID, messageID: String, outcome: SendOutcome) {
    self.entry = entry
    self.messageID = messageID
    self.outcome = outcome
  }
}

/// A message just put in the outbox: what ``MailEngine/sendDraft(_:onQueued:)`` and
/// ``MailEngine/send(from:to:cc:bcc:subject:text:attachments:onQueued:)`` tell their caller the
/// moment it is queued, before it is sent, so that a caller whose send is cut short (a task
/// cancelled, a process interrupted) knows which message is its own and can ask what became
/// of it (``MailEngine/sendOutcome(of:)``).
public struct QueuedMessage: Hashable, Sendable {
  /// Its entry in the outbox. Entry identifiers are never reused.
  public var entry: OutboxEntryID
  /// Its Message-ID, as its header holds it (with the angle brackets).
  public var messageID: String
  /// The account it is sent from.
  public var account: AccountID

  /// Creates a value.
  public init(entry: OutboxEntryID, messageID: String, account: AccountID) {
    self.entry = entry
    self.messageID = messageID
    self.account = account
  }
}

/// Sending (0026): a draft or a message composed in one call becomes a file, written once, and
/// an entry in its account's outbox; the account's sync sends the outbox.
///
/// ## Sending a message
/// ``sendDraft(_:)`` and ``send(from:to:cc:bcc:subject:text:attachments:)``:
///
/// 1. Checks: at least one recipient (``ComposeError/noRecipients``); the sender is always the
///    account's own address (white space at its ends removed), so a draft cannot be sent from
///    another account (0011).
/// 2. Writes the message (``MailContent/MessageWriter``): the Date in UTC, a new Message-ID,
///    the text as `format=flowed`, the attachments read a piece at a time. Addresses that are
///    not addr-specs, a line break in a header field and the like are refused here
///    (``MailContent/MessageWriterError``). With Bcc recipients, a second file with the Bcc
///    field and the same Message-ID is written for the Sent copy; the message sent has none.
/// 3. Checks its size against the size limit the account's outgoing server last announced
///    (``ComposeError/tooLarge(size:limit:)`` names both). No limit known: no check here; the
///    server's refusal then returns the message as a draft.
/// 4. Queues it in one transaction of the store with deleting the draft it came from
///    (``MailStore/MailDatabase/queueOutgoing(_:file:sentCopyFile:of:replacing:expecting:at:)``,
///    whose `replacing` does both): there is never a moment with both the draft and the queued
///    message, nor with neither. The same transaction checks that the draft is still as it was
///    read in step 1; when it was saved meanwhile (in this process or another), nothing is
///    queued, and the call starts again from step 1 with the draft as saved (up to three
///    times, then ``MailModel/OutgoingMailError/draftChanged(_:)``): an edit is never lost
///    under a send. A reply's entry keeps its original and kind, so that the original is
///    marked answered once it is sent.
/// 5. Sends, as the user's actions do (see `MailEngine+Actions.swift`): in a process that syncs
///    the account, its sync is asked to send the outbox now
///    (``SendOutcome/inOutbox(_:)``, `queued`; observe ``outboxUpdates(of:)``). In a process
///    that does not (the command-line client), the outbox of that account is sent now, with
///    its Sent copy appended, and the call returns once it is: ``SendOutcome/sent``,
///    ``SendOutcome/returned(_:)``, or ``SendOutcome/inOutbox(_:)`` with why it waits. While
///    another process holds the data directory's lock, it waits for it at most
///    ``MailSync/SyncPolicy/sendLockWait``, then leaves the message to that process:
///    ``SendOutcome/leftForSyncingProcess(_:)``.
///
/// Before step 4 nothing is stored, and a draft stays as it was. After it, the message is in
/// the outbox whatever else fails.
///
/// ## A send cut short
/// A caller that may cut a send short (a command-line client stopped by SIGINT, say) passes
/// `onQueued` (``sendDraft(_:onQueued:)``,
/// ``send(from:to:cc:bcc:subject:text:attachments:onQueued:)``): it is called once, right
/// after the transaction of step 4 commits, with the entry and the Message-ID
/// (``QueuedMessage``); never when nothing was queued. When the call then throws (cancelled in
/// step 5, say), the caller asks ``sendOutcome(of:)`` with that entry what became of its
/// message: never another message's fate, whatever else was queued meanwhile.
///
/// The accounts send independently (0011): one account's failure, hold or wait never delays
/// another's message.
extension MailEngine {
  // MARK: Sending

  /// Sends a draft as stored (see the extension's documentation). On success, the draft is
  /// gone: the outbox holds the message. A message the outbox returned is sent as it holds it
  /// (the text and attachments of ``returnedMessageContent(of:)``), as a new message (a new
  /// Message-ID), without restoring it first.
  ///
  /// - Throws: ``ComposeError/noRecipients``, ``ComposeError/tooLarge(size:limit:)``,
  ///   ``MailContent/MessageWriterError`` (an address that cannot be written, an attachment that
  ///   cannot be read), ``ComposeError/returnedMessageUnreadable(_:)``,
  ///   ``MailModel/OutgoingMailError/draftNotFound(_:)``,
  ///   ``MailModel/OutgoingMailError/draftChanged(_:)`` (it kept being saved while it was
  ///   sent; call again); the draft is kept, unchanged by this call (a returned message stays
  ///   unrestored). ``MailStore/DataDirectoryLockError/unusable(directory:code:)`` when the
  ///   data directory's lock file cannot be used. The store's errors.
  public nonisolated func sendDraft(_ id: DraftID) async throws -> SendResult {
    try await sendDraft(id, onQueued: nil)
  }

  /// Sends a draft as ``sendDraft(_:)`` does, and calls `onQueued` once its message is queued,
  /// before it is sent (see "A send cut short" in the extension's documentation).
  ///
  /// - Parameter onQueued: Called once, right after the message is queued (not when the call
  ///   fails before), with its entry and Message-ID; it must return at once.
  public nonisolated func sendDraft(
    _ id: DraftID, onQueued: (@Sendable (QueuedMessage) -> Void)?
  ) async throws -> SendResult {
    let storage = try outgoingStorage()
    for attempt in 1...Self.draftReadAttempts {
      let draft = try await existingDraft(id)
      let account = try await storedAccount(draft.accountID)
      let scratch = try ScratchDirectory(in: storage)
      defer { scratch.remove() }
      let content: DraftContent
      let stored: [StoredAttachment]
      if let file = draft.returned?.file {
        // Restored meanwhile: read again, and send the draft as restored.
        guard
          let returned = try await readReturnedMessageUnlessRestored(draft, file: file, storage)
        else { continue }
        content = returned.content
        stored = try returned.decodedAttachments(into: scratch)
      } else {
        content = draft.content
        stored = draft.attachments.map {
          StoredAttachment(
            url: storage.outgoingFileURL($0.file), name: $0.name, mediaType: $0.mediaType)
        }
      }
      let attachments = stored.map { attachment in
        let (type, charset) = Self.splitMediaType(attachment.mediaType)
        return OutgoingAttachment(
          source: .file(attachment.url), fileName: attachment.name, mediaType: type,
          charset: charset)
      }
      do {
        return try await compose(
          content, attachments: attachments, account: account, replacing: draft, storage,
          onQueued: onQueued)
      } catch OutgoingMailError.draftChanged(id) where attempt < Self.draftReadAttempts {
        continue
      }
    }
    throw OutgoingMailError.draftChanged(id)
  }

  /// Composes a new message and sends it as ``sendDraft(_:)`` does, without a draft: for a
  /// client that has the whole message at once (the command-line client). Nothing is stored
  /// when it fails before the message is queued.
  ///
  /// - Parameters:
  ///   - account: The account it is sent from, and whose address it is from.
  ///   - attachments: Files (or bytes) to attach, read a piece at a time as the message is
  ///     written; they may be moved or deleted once the call returns.
  /// - Throws: As ``sendDraft(_:)``; ``MailStore/MailStoreError/accountNotFound(_:)``.
  public nonisolated func send(
    from account: AccountID, to: [EmailAddress], cc: [EmailAddress] = [],
    bcc: [EmailAddress] = [], subject: String? = nil, text: String,
    attachments: [OutgoingAttachment] = []
  ) async throws -> SendResult {
    try await send(
      from: account, to: to, cc: cc, bcc: bcc, subject: subject, text: text,
      attachments: attachments, onQueued: nil)
  }

  /// Composes and sends a message as ``send(from:to:cc:bcc:subject:text:attachments:)`` does,
  /// and calls `onQueued` once it is queued, before it is sent (see "A send cut short" in the
  /// extension's documentation).
  ///
  /// - Parameter onQueued: Called once, right after the message is queued (not when the call
  ///   fails before), with its entry and Message-ID; it must return at once.
  public nonisolated func send(
    from account: AccountID, to: [EmailAddress], cc: [EmailAddress] = [],
    bcc: [EmailAddress] = [], subject: String? = nil, text: String,
    attachments: [OutgoingAttachment] = [], onQueued: (@Sendable (QueuedMessage) -> Void)?
  ) async throws -> SendResult {
    let storage = try outgoingStorage()
    let stored = try await storedAccount(account)
    let content = DraftContent(to: to, cc: cc, bcc: bcc, subject: subject, text: text)
    return try await compose(
      content, attachments: attachments, account: stored, replacing: nil, storage,
      onQueued: onQueued)
  }

  /// Writes, checks and queues a message, then sends it (the extension's steps). With
  /// `replacing`, the draft as read: queued in place of it only while it is stored as read.
  private nonisolated func compose(
    _ content: DraftContent, attachments: [OutgoingAttachment], account: Account,
    replacing draft: Draft?, _ storage: BodyStore,
    onQueued: (@Sendable (QueuedMessage) -> Void)?
  ) async throws -> SendResult {
    func cleaned(_ list: [EmailAddress]) -> [EmailAddress] {
      list.map {
        var address = MessageResponses.writable(
          EmailAddress(
            name: $0.name, address: $0.address.trimmingCharacters(in: .whitespacesAndNewlines)))
        if address.name?.trimmingCharacters(in: .whitespaces).isEmpty == true {
          address.name = nil
        }
        return address
      }
    }
    let to = cleaned(content.to)
    let cc = cleaned(content.cc)
    let bcc = cleaned(content.bcc)
    let recipients = Self.envelopeRecipients(to + cc + bcc)
    guard !recipients.isEmpty else { throw ComposeError.noRecipients }
    let identity = Self.identity(of: account)
    let now = clock.now
    var message = OutgoingMessage(
      from: identity, to: to, cc: cc, bcc: bcc, subject: content.subject ?? "", date: now,
      inReplyTo: content.inReplyTo.map { [$0] } ?? [], references: content.references,
      text: content.text, attachments: attachments)
    let scratch = try ScratchDirectory(in: storage)
    defer { scratch.remove() }
    let sentFile = scratch.file("message")
    let written = try MessageWriter().write(message, toFile: sentFile)
    let limit = try await database.sentSettings(of: account.id).outgoingSizeLimit
    if let limit, written.byteCount > limit {
      throw ComposeError.tooLarge(size: written.byteCount, limit: limit)
    }
    var files = [sentFile]
    if !bcc.isEmpty {
      message.messageID = written.messageID
      let copyFile = scratch.file("sent-copy")
      _ = try MessageWriter(options: MessageWriter.Options(includesBcc: true)).write(
        message, toFile: copyFile)
      files.append(copyFile)
    }
    let entry = OutboxMessage(
      kind: content.kind, sender: identity.address, recipients: recipients,
      requiresUTF8: written.needsSMTPUTF8, messageIDHeader: written.messageID, date: now,
      from: [identity], to: to, cc: cc, bcc: bcc, subject: content.subject,
      inReplyTo: content.inReplyTo, references: content.references,
      originalMessage: content.originalMessage)
    return try await queue(
      entry, files: files, of: account.id, replacing: draft, storage, onQueued: onQueued)
  }

  /// Queues a written message (copying its files into the store), tells `onQueued` once the
  /// queue's transaction committed, and sends it.
  private func queue(
    _ message: OutboxMessage, files: [URL], of account: AccountID, replacing draft: Draft?,
    _ storage: BodyStore, onQueued: (@Sendable (QueuedMessage) -> Void)?
  ) async throws -> SendResult {
    try await lifecycle.run {
      let database = self.database
      let now = clock.now
      var queued: OutboxEntryID?
      let (_, delivery) = try await recordAndSend([account], askingSyncing: true) {
        queued = try await storage.storeOutgoingFiles(files.map { .copy(of: $0) }, of: account) {
          stored in
          let entry = try await database.queueOutgoing(
            message, file: stored[0], sentCopyFile: stored.count > 1 ? stored[1] : nil,
            of: account, replacing: draft?.id, expecting: draft, at: now)
          onQueued?(
            QueuedMessage(entry: entry, messageID: message.messageIDHeader, account: account))
          return entry
        }
        return []
      }
      // The draft's attachments are in the message's file now.
      try? await storage.collectOutgoingFiles(account: account)
      guard let queued else { throw CancellationError() }
      return SendResult(
        entry: queued, messageID: message.messageIDHeader,
        outcome: try await outcome(
          of: queued, messageID: message.messageIDHeader, account: account,
          delivery: delivery[account]))
    }
  }

  /// What became of a message of the outbox, for a caller that holds only its entry: one
  /// whose send was cut short (``QueuedMessage``; "A send cut short" in the extension's
  /// documentation), or one sent again or retried (``sendAgain(_:)``, ``retrySending(of:)``)
  /// whose call threw. As the store holds it now, found by this entry only, never by what the
  /// message holds (another message may have the same subject and recipients):
  ///
  /// - Still in the outbox: ``SendOutcome/inOutbox(_:)`` with its state (queued, waiting,
  ///   held, being sent, may have been sent); ``SendOutcome/sent`` when it was sent and only
  ///   its Sent copy waits for a Sent mailbox (``MailModel/OutboxState/sentCopyWaiting``).
  /// - Gone, and this engine's store recorded it sent: ``SendOutcome/sent``.
  /// - Gone, and this engine's store returned it as a draft (the server refused it for good,
  ///   or the user took it back): ``SendOutcome/returned(_:)`` with the draft made from this
  ///   entry, while that draft is stored.
  /// - Otherwise ``SendOutcome/noLongerInOutbox``: another process sent, discarded or returned
  ///   it, or its returned draft is gone meanwhile; which of these cannot be told here.
  ///
  /// Never ``SendOutcome/leftForSyncingProcess(_:)``: whether another process held the lock is
  /// the send's to tell; a message left to it is ``SendOutcome/inOutbox(_:)``, `queued`.
  ///
  /// - Throws: The store's errors.
  public nonisolated func sendOutcome(of entry: OutboxEntryID) async throws -> SendOutcome {
    try await outcome(of: entry, messageID: nil, account: nil, delivery: nil)
  }

  /// What became of an outbox entry, as the store has it now (see ``sendOutcome(of:)``). With
  /// its Message-ID and account, also a draft another process returned it as: found by that
  /// Message-ID, which is written new for every message queued (a returned message sent again
  /// gets a new one), so it is this entry's draft and no other message's.
  private nonisolated func outcome(
    of entry: OutboxEntryID, messageID: String?, account: AccountID?, delivery: ActionDelivery?
  ) async throws -> SendOutcome {
    if let found = try await database.outboxEntry(entry) {
      if found.state == .sentCopyWaiting { return .sent }
      if delivery == .leftForSyncingProcess { return .leftForSyncingProcess(found) }
      return .inOutbox(found)
    }
    if database.wasSentInThisProcess(entry) { return .sent }
    if let draft = database.draftReturnedInThisProcess(entry) {
      return try await database.draft(draft).map { .returned($0) } ?? .noLongerInOutbox
    }
    if let messageID, let account,
      let returned = try await database.drafts(of: account).first(where: {
        $0.returned?.messageIDHeader == messageID
      })
    {
      return .returned(returned)
    }
    return .noLongerInOutbox
  }

  /// The envelope's recipients: each address once (``MailContent/MessageResponses/sameAddress(_:_:)``),
  /// in order.
  static func envelopeRecipients(_ addresses: [EmailAddress]) -> [String] {
    var kept: [EmailAddress] = []
    for address in addresses
    where !address.address.isEmpty
      && !kept.contains(where: {
        MessageResponses.sameAddress($0, address)
      })
    {
      kept.append(address)
    }
    return kept.map(\.address)
  }

  // MARK: The outbox

  /// An account's outbox, oldest first: each message with its state, its last failure and
  /// when it is tried again, and the account's hold on sending. Messages sent that wait only
  /// for a Sent mailbox to file their copy are listed too
  /// (``MailModel/OutboxState/sentCopyWaiting``).
  public nonisolated func outbox(of account: AccountID) async throws -> [OutboxEntry] {
    try await database.outbox(of: account)
  }

  /// An account's outbox as ``outbox(of:)`` lists it: first the current list, then a new one
  /// after each change (in this process or another). Only the newest unread list is kept.
  public nonisolated func outboxUpdates(of account: AccountID)
    -> some AsyncSequence<[OutboxEntry], any Error> & Sendable
  {
    database.observeOutbox(of: account)
  }

  /// One message of the outbox, as ``outbox(of:)`` lists it, or `nil` when it is not stored
  /// (sent, returned or discarded).
  public nonisolated func outboxEntry(_ id: OutboxEntryID) async throws -> OutboxEntry? {
    try await database.outboxEntry(id)
  }

  /// Sends a message of the outbox again, at the user's request: one that may have been sent
  /// (``MailModel/OutboxState/mayHaveBeenSent``; the user accepts that it may arrive twice) is
  /// queued afresh, its failures forgotten; one that waits for its next attempt is due at
  /// once. Then it is sent as a new message is (see the extension's documentation).
  ///
  /// - Throws: ``MailModel/OutgoingMailError/outboxEntryNotFound(_:)``;
  ///   ``MailModel/OutgoingMailError/transitionNotAllowed(_:from:_:)`` in any other state.
  public func sendAgain(_ id: OutboxEntryID) async throws -> SendResult {
    let entry = try await existingEntry(id)
    let account = entry.accountID
    return try await lifecycle.run {
      let (_, delivery) = try await recordAndSend([account], askingSyncing: true) {
        try await database.sendAgain(id)
        return []
      }
      return SendResult(
        entry: id, messageID: entry.message.messageIDHeader,
        outcome: try await outcome(
          of: id, messageID: entry.message.messageIDHeader, account: account,
          delivery: delivery[account]))
    }
  }

  /// Marks a message that may have been sent as sent, at the user's word (it arrived): it
  /// leaves the outbox, its Sent copy is filed as the account's mode says (appended to the
  /// Sent mailbox, waiting for one, or none when the provider files it itself or copies are
  /// off), and a reply's original is marked answered. The append and the flag go through the
  /// queue of the user's actions and are sent as an action is.
  ///
  /// Only from ``MailModel/OutboxState/mayHaveBeenSent``, checked in the store's transaction:
  /// never while an attempt is in flight (``MailModel/OutboxState/sending``,
  /// ``MailModel/OutboxState/awaitingAnswer``), whose own answer decides.
  ///
  /// - Returns: What became of the queue's operations (the append, the flag).
  /// - Throws: ``MailModel/OutgoingMailError/outboxEntryNotFound(_:)``;
  ///   ``MailModel/OutgoingMailError/transitionNotAllowed(_:from:_:)`` for a message that is
  ///   not ``MailModel/OutboxState/mayHaveBeenSent``; nothing changed.
  @discardableResult
  public func markAsSent(_ id: OutboxEntryID) async throws -> ActionDelivery {
    let entry = try await existingEntry(id)
    let account = try await storedAccount(entry.accountID)
    let storage = try outgoingStorage()
    return try await lifecycle.run {
      let (_, delivery) = try await recordAndSend([account.id], askingSyncing: true) {
        let settings = try await database.sentSettings(of: account.id)
        let copy: SentCopyDisposition
        switch effectiveMode(settings, account) {
        case .append: copy = settings.sentMailbox.map { .append(to: $0) } ?? .waitForMailbox
        case .providerFiles, .none: copy = .none
        }
        _ = try await database.markAsSent(id, at: clock.now, copy: copy)
        guard entry.message.kind == .reply || entry.message.kind == .replyAll,
          let original = entry.message.originalMessage
        else { return [] }
        // The original may be gone meanwhile: nothing to mark then.
        return (try? await sync.record(.setFlag(.answered, true), on: [original])) ?? []
      }
      try? await storage.collectOutgoingFiles(account: account.id)
      return delivery[account.id] ?? .queued(nil)
    }
  }

  /// Discards a message from the outbox, unsent (or, for one that waits for a Sent mailbox,
  /// without its Sent copy). Not while it is being sent: from
  /// ``MailModel/OutboxState/sending`` and ``MailModel/OutboxState/awaitingAnswer`` the store's
  /// transaction refuses it, and the attempt's own answer decides (sent, waiting, returned, or
  /// may have been sent, which can then be discarded). From ``MailModel/OutboxState/queued``
  /// or ``MailModel/OutboxState/waiting`` the entry is gone at once, and an attempt about to
  /// begin finds nothing to send.
  ///
  /// - Throws: ``MailModel/OutgoingMailError/outboxEntryNotFound(_:)``;
  ///   ``MailModel/OutgoingMailError/transitionNotAllowed(_:from:_:)`` while an attempt is in
  ///   flight; nothing changed.
  public nonisolated func discardFromOutbox(_ id: OutboxEntryID) async throws {
    let storage = try outgoingStorage()
    let entry = try await existingEntry(id)
    try await database.discardOutboxEntry(id)
    try? await storage.collectOutgoingFiles(account: entry.accountID)
  }

  /// Takes a message back from the outbox into the drafts, unsent, with its text and
  /// attachments (``restoreReturnedMessage(_:)``), for the user to change and send again. Its
  /// reason is ``MailModel/SendFailure/Reason/takenBack``.
  ///
  /// Only while it is certainly unsent, checked in the store's transaction: queued, waiting,
  /// or in an attempt that has not begun its end of data (``MailModel/OutboxState/sending``;
  /// that attempt then stops before the end of data, so the message does not go out). Never
  /// once the end of data may be out (``MailModel/OutboxState/awaitingAnswer``,
  /// ``MailModel/OutboxState/mayHaveBeenSent``): the server may have accepted it, and taking
  /// it back could send it twice.
  ///
  /// - Returns: The new draft.
  /// - Throws: ``MailModel/OutgoingMailError/outboxEntryNotFound(_:)``;
  ///   ``MailModel/OutgoingMailError/transitionNotAllowed(_:from:_:)`` in any other state;
  ///   nothing changed.
  public nonisolated func returnToDrafts(_ id: OutboxEntryID) async throws -> Draft {
    let storage = try outgoingStorage()
    let entry = try await existingEntry(id)
    let draft = try await database.takeBackToDrafts(id, at: clock.now)
    try? await storage.collectOutgoingFiles(account: entry.accountID)
    return try await restoreReturnedMessage(draft)
  }

  /// Sends an account's outbox again at the user's request ("try again"): releases the hold a
  /// failure that needs the user put on the account's sending (``MailModel/SendingHold``) and
  /// makes the messages that wait for their next attempt due now, then sends as a new message
  /// is (see the extension's documentation). Messages that may have been sent stay as they
  /// are: each needs ``sendAgain(_:)`` or ``markAsSent(_:)``.
  ///
  /// For the command-line client after the user fixed what held the account (a rejected
  /// password is better fixed with ``setOutgoingServer(_:password:for:checkingWith:)``, which
  /// releases the hold itself), and for the apps' "try again". In a process that syncs the
  /// account, its sync sends at once; in another, the call sends now and returns once it has.
  ///
  /// - Returns: What became of each message that was unsent in the outbox when the call began.
  /// - Throws: ``MailStore/MailStoreError/accountNotFound(_:)``; the lock's and the store's
  ///   errors.
  @discardableResult
  public func retrySending(of account: AccountID) async throws -> [OutboxEntryID: SendOutcome] {
    _ = try await storedAccount(account)
    return try await lifecycle.run {
      let database = self.database
      let before = try await database.outbox(of: account).filter { $0.state.isUnsent }
      let (_, delivery) = try await recordAndSend([account], askingSyncing: true) {
        try await database.releaseSendingHold(of: account)
        for entry in try await database.outbox(of: account)
        where entry.state == .waiting && entry.retryAfter != nil {
          // Sent, discarded or returned meanwhile: nothing to do.
          try? await database.sendAgain(entry.id)
        }
        return []
      }
      var outcomes: [OutboxEntryID: SendOutcome] = [:]
      for entry in before {
        outcomes[entry.id] = try await outcome(
          of: entry.id, messageID: entry.message.messageIDHeader, account: account,
          delivery: delivery[account])
      }
      return outcomes
    }
  }

  // MARK: Sent copies

  /// An account's Sent settings: the Sent mailbox the server marks and the one the user chose,
  /// the Sent-copy mode chosen (`nil`: the provider's default, see ``sentCopyMode(of:)``), the
  /// outgoing server's size limit, and the hold on sending.
  public nonisolated func sentSettings(of account: AccountID) async throws -> SentSettings {
    try await database.sentSettings(of: account)
  }

  /// An account's Sent settings: the current ones first, then after each change.
  public nonisolated func sentSettingsUpdates(of account: AccountID)
    -> some AsyncSequence<SentSettings, any Error> & Sendable
  {
    database.observeSentSettings(of: account)
  }

  /// The Sent-copy mode an account uses: the user's choice, else the provider's default
  /// (``MailModel/SentCopyMode/providerFiles`` for a provider that files sent messages in Sent
  /// itself, such as Gmail; otherwise ``MailModel/SentCopyMode/append``).
  public nonisolated func sentCopyMode(of account: AccountID) async throws -> SentCopyMode {
    let stored = try await storedAccount(account)
    return effectiveMode(try await database.sentSettings(of: account), stored)
  }

  private nonisolated func effectiveMode(_ settings: SentSettings, _ account: Account)
    -> SentCopyMode
  {
    settings.copyMode
      ?? (providerFactory(account).filesSentMessagesItself ? .providerFiles : .append)
  }

  /// Chooses the mailbox an account's Sent copies are appended to, for a server that marks
  /// none as Sent, or clears the choice (`nil`). The server's mark wins while there is one.
  /// Sent messages whose copies waited for a Sent mailbox are filed there now (in a process
  /// that may send; otherwise by the next send or sync).
  ///
  /// - Throws: ``MailStore/MailStoreError/accountNotFound(_:)``;
  ///   ``MailStore/MailStoreError/mailboxNotFound(_:)``; ``MailStore/MailStoreError/invalidAction(_:)``
  ///   for another account's mailbox.
  public func setSentMailbox(_ mailbox: MailboxID?, for account: AccountID) async throws {
    try await database.setSentMailbox(mailbox, for: account)
    try await fileWaitingCopies(of: account)
  }

  /// Chooses how an account's Sent copies are made (``MailModel/SentCopyMode``), or goes back
  /// to the provider's default (`nil`). Applies to messages sent from now on, and to those whose
  /// copies wait for a Sent mailbox (filed now, as ``setSentMailbox(_:for:)`` says).
  ///
  /// - Throws: ``MailStore/MailStoreError/accountNotFound(_:)``.
  public func setSentCopyMode(_ mode: SentCopyMode?, for account: AccountID) async throws {
    try await database.setSentCopyMode(mode, for: account)
    try await fileWaitingCopies(of: account)
  }

  /// Sends the account's outbox when Sent copies wait in it, so that they are filed now.
  private func fileWaitingCopies(of account: AccountID) async throws {
    guard try await database.outbox(of: account).contains(where: { $0.state == .sentCopyWaiting })
    else { return }
    try await lifecycle.run {
      _ = try await recordAndSend([account], askingSyncing: true) { [] }
    }
  }

  /// The Sent copies of an account kept on this device only: the server refused them, a
  /// failure stopped them, or the Sent mailbox is gone. Each can be tried again
  /// (``retrySentCopy(_:)``) or discarded (``discardKeptSentCopy(_:)``).
  public nonisolated func sentCopiesKeptOnDevice(of account: AccountID) async throws
    -> [KeptSentCopy]
  {
    try await database.sentCopiesKeptOnDevice(of: account)
  }

  /// The kept Sent copies of an account: the current list first, then after each change.
  public nonisolated func keptSentCopyUpdates(of account: AccountID)
    -> some AsyncSequence<[KeptSentCopy], any Error> & Sendable
  {
    database.observeSentCopiesKeptOnDevice(of: account)
  }

  /// Tries a Sent copy kept on this device again: it is appended to the account's Sent
  /// mailbox through the queue of the user's actions, sent as an action is.
  ///
  /// - Returns: What became of the append.
  /// - Throws: ``MailModel/OutgoingMailError/sentCopyNotKept(_:)`` for a copy that is not
  ///   kept; ``MailModel/OutgoingMailError/noSentMailbox(_:)`` for an account without a Sent
  ///   mailbox (the user chooses one first).
  @discardableResult
  public func retrySentCopy(_ copy: SentCopyID) async throws -> ActionDelivery {
    let account = try await keptCopyAccount(copy)
    return try await lifecycle.run {
      let (_, delivery) = try await recordAndSend([account], askingSyncing: true) {
        [try await database.retrySentCopy(copy)]
      }
      return delivery[account] ?? .queued(nil)
    }
  }

  /// Discards a Sent copy kept on this device: the message stays sent, without a copy in Sent.
  ///
  /// - Throws: ``MailModel/OutgoingMailError/sentCopyNotKept(_:)``.
  public nonisolated func discardKeptSentCopy(_ copy: SentCopyID) async throws {
    let account = try await keptCopyAccount(copy)
    try await database.discardKeptSentCopy(copy)
    try? await outgoingFiles?.collectOutgoingFiles(account: account)
  }

  private nonisolated func keptCopyAccount(_ copy: SentCopyID) async throws -> AccountID {
    for account in try await database.accounts()
    where try await database.sentCopiesKeptOnDevice(of: account.id).contains(where: {
      $0.id == copy
    }) {
      return account.id
    }
    throw OutgoingMailError.sentCopyNotKept(copy)
  }

  private nonisolated func existingEntry(_ id: OutboxEntryID) async throws -> OutboxEntry {
    guard let entry = try await database.outboxEntry(id) else {
      throw OutgoingMailError.outboxEntryNotFound(id)
    }
    return entry
  }
}
