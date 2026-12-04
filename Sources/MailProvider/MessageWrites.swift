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
    /// A copy into the target, then a removal of the copied messages from the source: after a
    /// lost answer a message may be in both. To save progress between the two steps, take them
    /// separately with ``MailProviderSession/copyMessages(in:validity:uids:to:)`` and
    /// ``MailProviderSession/removeMessages(in:validity:uids:)``.
    case copyThenRemove
  }

  /// How the backend moves messages.
  public var move: Move
  /// Whether the backend can remove chosen messages for good without touching any other. When
  /// it cannot, ``MailProviderSession/removeMessages(in:validity:uids:)`` only marks them
  /// deleted (``MailModel/MessageFlags/deleted``) and throws
  /// ``MailProviderError/Kind/unsupported``, and a move of kind ``Move/copyThenRemove`` leaves
  /// its sources marked deleted (``MoveResult/sourcesRemoved`` is `false`).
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
  /// UID in the target, valid with `validity` (the target's). A requested UID absent from the
  /// map did not exist: nothing was done to it. This is proof that each mapped message is in
  /// the target.
  case reported(validity: MailboxValidity, uids: [UInt32: UInt32])
  /// The backend did the work but did not say which messages it copied or moved, nor their new
  /// UIDs (an IMAP server without UIDPLUS). Every requested message that existed was copied or
  /// moved; find the copies by other means.
  case notReported
}

/// What ``MailProviderSession/moveMessages(in:validity:uids:to:)`` did.
public struct MoveResult: Hashable, Sendable {
  /// The moved messages' new UIDs, when the backend reports them.
  public var newUIDs: NewUIDs
  /// Whether the moved messages are gone from the source. `false` only for a backend that moves
  /// by copying and cannot remove chosen messages (``WriteSupport/removesChosenMessages``): the
  /// sources are then copied and marked deleted, and stay in the source until a client removes
  /// the deleted messages of that mailbox.
  public var sourcesRemoved: Bool

  /// Creates a value.
  public init(newUIDs: NewUIDs, sourcesRemoved: Bool) {
    self.newUIDs = newUIDs
    self.sourcesRemoved = sourcesRemoved
  }
}
