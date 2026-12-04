import MailModel
import MailProvider

// MARK: - Changing messages

extension FakeMailServer {
  /// Where a copy or a move put messages: the target's validity, and each copied source UID's
  /// new UID.
  struct Copied: Sendable {
    var validity: UInt32
    var uids: [UInt32: UInt32]
  }

  /// Chooses what sessions opened from now on report as their
  /// ``MailProvider/MailProviderSession/writeSupport``, and how they work: by default a move in
  /// one step, and removals of chosen messages, as an IMAP server with MOVE and UIDPLUS. A
  /// support that does not remove chosen messages works as a server without UIDPLUS: its copies
  /// and moves never report new UIDs, so its moves by copy leave their sources untouched.
  public func setWriteSupport(_ support: WriteSupport) {
    state.withLock { $0.writeSupport = support }
  }

  /// Chooses whether copies and moves report the new UIDs (the default, when there are any and
  /// the write support allows) or ``MailProvider/NewUIDs/notReported``, as an IMAP server whose
  /// COPYUID is missing or not trusted.
  public func setReportsNewUIDs(_ reports: Bool) {
    state.withLock { $0.reportsNewUIDs = reports }
  }

  var writeSupport: WriteSupport { state.withLock { $0.writeSupport } }

  /// The inbox spelled `INBOX`, as the provider contract allows any case for it.
  static func normalized(_ path: String) -> String {
    path.uppercased() == "INBOX" ? "INBOX" : path
  }

  /// Adds (or removes) flags and keywords of the messages of `uids` that exist, giving each
  /// message that changed a new mod-sequence.
  func storeFlags(
    in path: String, validity: MailboxValidity, uids: MessageUIDSet, _ flags: MessageFlags,
    _ keywords: Set<String>, adding: Bool
  ) throws {
    try mutate(path, validity) { mailbox, _ in
      for uid in mailbox.uids.intersection(uids).ascending {
        guard var header = mailbox.messages[uid]?.header else { continue }
        let before = (header.flags, header.keywords)
        if adding {
          header.flags.formUnion(flags)
          header.keywords.formUnion(keywords)
        } else {
          header.flags.subtract(flags)
          header.keywords = header.keywords.filter { keyword in
            !keywords.contains { $0.lowercased() == keyword.lowercased() }
          }
        }
        guard before != (header.flags, header.keywords) else { continue }
        let modSequence = mailbox.bump()
        mailbox.messages[uid]?.header = header
        mailbox.messages[uid]?.modSequence = modSequence
      }
    }
  }

  /// Copies the messages of `uids` that exist to `target`, in ascending UID order, keeping
  /// their flags; with `removingSources`, removes them from the source in the same step (a move
  /// in one step).
  func copy(
    from path: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String,
    removingSources: Bool
  ) throws -> Copied {
    let target = Self.normalized(target)
    return try mutate(path, validity) { source, state in
      guard var destination = state.mailboxes[target] else {
        throw MailProviderError(
          .mailboxNotFound, "no mailbox \(target)", mailbox: target, sessionEnded: false)
      }
      guard destination.info.isSelectable else {
        throw MailProviderError(
          .permanent, "the mailbox \(target) cannot hold messages", sessionEnded: false)
      }
      var copied = Copied(validity: destination.validity, uids: [:])
      for uid in source.uids.intersection(uids).ascending {
        guard var message = source.messages[uid] else { continue }
        let newUID = destination.nextUID
        destination.nextUID += 1
        message.header.uid = newUID
        message.modSequence = destination.bump()
        destination.messages[newUID] = message
        copied.uids[uid] = newUID
      }
      state.mailboxes[target] = destination
      if removingSources {
        Self.remove(MessageUIDSet(uids: copied.uids.keys), from: &source, state)
      }
      return copied
    }
  }

  /// Removes the messages of `uids` that exist and are marked deleted, and no other.
  func expungeDeleted(in path: String, validity: MailboxValidity, uids: MessageUIDSet) throws {
    try mutate(path, validity) { mailbox, state in
      let deleted = mailbox.uids.intersection(uids).ascending.filter {
        mailbox.messages[$0]?.header.flags.contains(.deleted) == true
      }
      Self.remove(MessageUIDSet(uids: deleted), from: &mailbox, state)
    }
  }

  /// What a session with `support` reports for a copy, as an IMAP server would: the new UIDs,
  /// unless the server is set not to, cannot (it does not remove chosen messages: no UIDPLUS,
  /// so no COPYUID), or has none to name (nothing was copied).
  func newUIDs(_ copied: Copied, _ support: WriteSupport) -> NewUIDs {
    guard state.withLock({ $0.reportsNewUIDs }), support.removesChosenMessages,
      !copied.uids.isEmpty
    else { return .notReported }
    return .reported(validity: MailboxValidity(uidValidity: copied.validity), uids: copied.uids)
  }

  private static func remove(
    _ uids: MessageUIDSet, from mailbox: inout MailboxState, _ state: State
  ) {
    for uid in mailbox.uids.intersection(uids).ascending {
      mailbox.messages[uid] = nil
      let modSequence = state.removalsMoveChangeCursor ? mailbox.bump() : mailbox.highestModSequence
      mailbox.removed.append((uid, modSequence))
    }
  }

  /// Runs `body` on the mailbox at `path` after checking its validity, and stores the result.
  /// A missing mailbox is ``MailProvider/MailProviderError/Kind/mailboxNotFound`` naming it.
  private func mutate<T>(
    _ path: String, _ validity: MailboxValidity,
    _ body: (inout MailboxState, inout State) throws -> T
  ) throws -> T {
    let path = Self.normalized(path)
    return try state.withLock { state in
      guard var mailbox = state.mailboxes[path] else {
        throw MailProviderError(
          .mailboxNotFound, "no mailbox \(path)", mailbox: path, sessionEnded: false)
      }
      guard mailbox.info.isSelectable else {
        throw MailProviderError(
          .permanent, "the mailbox \(path) cannot be opened", sessionEnded: false)
      }
      let current = MailboxValidity(uidValidity: mailbox.validity)
      guard current == validity else {
        throw MailProviderError(
          .mailboxReset, "the validity of \(path) is \(current), not \(validity)",
          sessionEnded: false)
      }
      let result = try body(&mailbox, &state)
      state.mailboxes[path] = mailbox
      return result
    }
  }
}
