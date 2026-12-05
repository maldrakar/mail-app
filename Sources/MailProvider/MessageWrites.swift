import MailModel

/// A change to the flags and keywords of messages: some to add, some to remove. Flags and
/// keywords not named are left as they are, so changes made by other clients to them survive.
/// There is no way to replace a message's whole set. (Named apart from the store's
/// `FlagChange`, which a module may import alongside.)
public struct FlagEdit: Hashable, Sendable {
  /// System flags to add.
  public var addFlags: MessageFlags
  /// System flags to remove.
  public var removeFlags: MessageFlags
  /// Keywords to add (user-defined flags such as `$Forwarded`).
  public var addKeywords: Set<String>
  /// Keywords to remove.
  public var removeKeywords: Set<String>

  /// Creates a change.
  public init(
    addFlags: MessageFlags = [], removeFlags: MessageFlags = [], addKeywords: Set<String> = [],
    removeKeywords: Set<String> = []
  ) {
    self.addFlags = addFlags
    self.removeFlags = removeFlags
    self.addKeywords = addKeywords
    self.removeKeywords = removeKeywords
  }

  /// Whether the change adds and removes nothing.
  public var isEmpty: Bool {
    addFlags.isEmpty && removeFlags.isEmpty && addKeywords.isEmpty && removeKeywords.isEmpty
  }
}

/// What a session's backend can do when it changes messages, so that a caller can plan moves
/// and removals that stay safe when an answer is lost (see
/// ``MailProviderSession/moveMessages(in:validity:uids:to:)``).
///
/// It does not change during a session.
public struct WriteSupport: Hashable, Sendable {
  /// How the backend moves messages to another mailbox.
  public enum Move: Hashable, Sendable {
    /// One step on the server: whatever happens, even when the answer is lost, each message is
    /// either in the target or untouched in the source. After a lost answer, a message still in
    /// the source was not moved.
    case singleStep
    /// A copy into the target, then a removal from the source of only the messages the backend
    /// named as copied: after a lost answer a message may be in both. When the backend does not
    /// name the copies, the sources are left untouched (see ``MoveResult/Sources/untouched``).
    /// To save progress between the two steps, take them separately with
    /// ``MailProviderSession/copyMessages(in:validity:uids:to:)`` and
    /// ``MailProviderSession/removeMessages(in:validity:uids:)``.
    case copyThenRemove
  }

  /// How the backend moves messages.
  public var move: Move
  /// Whether the backend can remove chosen messages for good without touching any other. When
  /// it cannot, ``MailProviderSession/removeMessages(in:validity:uids:)`` only marks them
  /// deleted (``MailModel/MessageFlags/deleted``) and throws
  /// ``MailProviderError/Kind/unsupported``, and copies and moves never report new UIDs
  /// (``NewUIDs/notReported``), so a move of kind ``Move/copyThenRemove`` leaves its sources
  /// untouched.
  public var removesChosenMessages: Bool

  /// Creates a value.
  public init(move: Move, removesChosenMessages: Bool) {
    self.move = move
    self.removesChosenMessages = removesChosenMessages
  }
}

/// Where a copy or a move put messages: their new UIDs in the target, when the backend says.
public enum NewUIDs: Hashable, Sendable {
  /// The backend named the new UIDs. `uids` maps each source UID that was copied or moved to its
  /// UID in the target, valid with `validity` (the target's). This is proof that each mapped
  /// message is in the target. A requested UID absent from the map is no proof of anything about
  /// its message: it may not have existed, or (for a move of kind
  /// ``WriteSupport/Move/copyThenRemove``) the backend did not name it as copied, and it may
  /// still be in the source, untouched, with or without a copy in the target.
  case reported(validity: MailboxValidity, uids: [UInt32: UInt32])
  /// The backend accepted the work but gave no usable account of it: it cannot name new UIDs
  /// (an IMAP server without UIDPLUS), none of the requested messages existed (there was
  /// nothing to name), or its account was inconsistent and is not trusted. Every requested
  /// message that existed was copied or moved as far as the backend says; this is no proof
  /// that any one of them is in the target, so find the copies by other means.
  case notReported
}

/// What ``MailProviderSession/moveMessages(in:validity:uids:to:)`` did.
public struct MoveResult: Hashable, Sendable {
  /// What a move did to its sources.
  public enum Sources: Hashable, Sendable {
    /// Every moved message is gone from the source. With ``NewUIDs/reported(validity:uids:)``
    /// those are exactly the mapped source UIDs; the requested UIDs absent from the map did not
    /// exist (or, for a move by copy, were not named as copied) and are untouched. With
    /// ``NewUIDs/notReported`` (a move in one step only) every requested message that existed
    /// is gone.
    case removed
    /// The source was not changed at all: no message removed, none marked deleted. Only a move
    /// of kind ``WriteSupport/Move/copyThenRemove`` whose copy the backend did not prove gives
    /// this, always with ``NewUIDs/notReported``: the requested messages were copied as far as
    /// the backend says, and stay in the source as they were. To finish the move, find the
    /// copies in the target by other means, then call
    /// ``MailProviderSession/removeMessages(in:validity:uids:)`` for the sources found there.
    case untouched
  }

  /// The moved messages' new UIDs, when the backend reports them.
  public var newUIDs: NewUIDs
  /// What the move did to its sources.
  public var sources: Sources

  /// Creates a value.
  public init(newUIDs: NewUIDs, sources: Sources) {
    self.newUIDs = newUIDs
    self.sources = sources
  }
}
