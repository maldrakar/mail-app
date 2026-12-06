import Foundation
import MailModel

/// A source of one account's mail: the interface the sync engine codes against (0005).
///
/// A provider is a value describing how to reach an account; it holds no connection and no
/// secret. Each ``openSession()`` connects and signs in anew (fetching the credential from the
/// credential store each time). Providers hold no global state, so any number of accounts can
/// have providers and sessions at the same time.
///
/// Reconnecting is the caller's decision: a provider never reconnects on its own.
public protocol MailProvider: Sendable {
  /// Connects to the account's server and signs in.
  ///
  /// When no credential is stored, throws ``MailProviderError/Kind/credentialsMissing`` before
  /// making any connection: the engine checks again periodically, which must cost nothing on
  /// the server.
  ///
  /// - Throws: ``MailProviderError`` (``MailProviderError/Kind/credentialsMissing``,
  ///   ``MailProviderError/Kind/authenticationRejected``, ``MailProviderError/Kind/transient``,
  ///   ``MailProviderError/Kind/secureConnectionFailed``, ``MailProviderError/Kind/unsupported``,
  ///   ``MailProviderError/Kind/permanent``, ``MailProviderError/Kind/cancelled``).
  func openSession() async throws -> any MailProviderSession

  // MARK: Sending (0026)

  /// Submits `message` to `envelope`'s recipients through the account's outgoing server,
  /// signing in with the account's outgoing credential (its separate outgoing secret when one
  /// is set, else the account's secret). Each call makes its own connection and ends it; it
  /// needs no session, and calls for different accounts run side by side.
  ///
  /// `beforeCommitting` is called once, when the whole message has been handed over and only
  /// the final confirmation remains (0026: the moment to save progress before the end of the
  /// message is sent). Every failure before it returns is ``SubmissionOutcome/notSent(_:)``;
  /// after it returns, a failure may mean the message was accepted
  /// (``SubmissionOutcome/mayHaveBeenAccepted(_:)``). It is not called when the submission
  /// fails before that point (no connection, credentials, a refused recipient, a message too
  /// large, ...). When it throws, the submission stops without the message's end: the outcome
  /// is ``SubmissionOutcome/notSent(_:)`` with
  /// ``OutgoingFailure/Reason/stoppedBeforeCommitting`` (category
  /// ``OutgoingFailure/Category/waits``). No timeout runs while it is awaited; the server may
  /// drop the connection meanwhile, which is then a failure before the end, not sent.
  ///
  /// Never throws: every outcome, cancellation included, is in the result (see
  /// ``SubmissionOutcome`` for the line between "not sent" and "may have been accepted").
  func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult

  /// Checks the account's outgoing server without sending anything: connects, secures the
  /// connection, signs in with the outgoing credential as
  /// ``submit(_:envelope:beforeCommitting:)`` does, and
  /// leaves.
  ///
  /// - Returns: What the server offers.
  /// - Throws: The failure, classified as for a submission (``OutgoingFailure/Reason``; never
  ///   ``OutgoingFailure/Reason/recipientRefused(address:temporary:)``,
  ///   ``OutgoingFailure/Reason/recipientLimit(accepted:limit:)`` or
  ///   ``OutgoingFailure/Reason/tooLarge(limit:)``).
  func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo

  /// Whether the provider files a copy of each submitted message in the account's Sent mailbox
  /// itself, so the caller must not add one (0026). A default from the account's provider kind,
  /// not detected: Gmail, Microsoft and Fastmail file their own; every other kind does not.
  var filesSentMessagesItself: Bool { get }
}

extension MailProvider {
  /// Submits `message` without acting at the moment before the final confirmation: the same as
  /// ``submit(_:envelope:beforeCommitting:)`` with a `beforeCommitting` that does nothing (a
  /// protocol requirement cannot have a default argument). For callers that save no progress
  /// during a submission; the outbox (0026) uses the requirement.
  public func submit(_ message: OutgoingMessageFile, envelope: SubmissionEnvelope) async
    -> SubmissionResult
  {
    await submit(message, envelope: envelope, beforeCommitting: {})
  }
}

/// One signed-in session with an account's server.
///
/// ## Lifetime
/// A session corresponds to one connection (for IMAP, exactly one TCP connection). It ends when
/// ``close()`` is called or after an error with ``MailProviderError/sessionEnded`` set (a
/// dropped connection, a timeout, a protocol violation, cancellation of a running call). After
/// that, every call throws ``MailProviderError/sessionHasEnded(_:)`` (a
/// ``MailProviderError/Kind/transient`` error); open a new session to continue. Errors with
/// `sessionEnded == false` (a missing mailbox or message, a reset mailbox, a refused request)
/// leave the session usable.
///
/// ## One operation at a time
/// A session runs one operation at a time, including the whole closure of a streamed call. A
/// call made while another runs fails with ``MailProviderError/Kind/invalidRequest`` and changes
/// nothing. Use one session per concurrent activity (one per account for sync).
///
/// ## Messages and mailboxes
/// - Mailboxes are named by ``ProviderMailbox/path``.
/// - Messages are named by a UID: a number unique within one mailbox, never 0, assigned in
///   ascending order as messages arrive, and valid only together with the mailbox's
///   ``MailboxValidity``. Calls that take UIDs also take the validity the caller's UIDs belong
///   to, and throw ``MailProviderError/Kind/mailboxReset`` when the mailbox's validity is now
///   different.
///
/// This is IMAP's model, and the store's (numeric UIDs per mailbox, the path as a mailbox's
/// identity, numeric validity and cursor columns). Decision 0005 accepts the risk that it fits
/// IMAP best. A backend with string identifiers (Microsoft Graph, JMAP, the Gmail API) is
/// expected to fit in like this:
/// - message UIDs: the backend keeps a local, persistent map from its message ids to numbers it
///   assigns in ascending order as it first sees messages; a new map is a new validity;
/// - mailbox paths: its folder ids serve as paths (a display name separate from the id needs a
///   model change);
/// - validity and cursor: its tokens are strings, which the v1 store columns cannot hold
///   (`MailboxSyncState(storing:)` returns `nil`); such a backend needs a store migration with
///   text columns first.
///
/// ## Streamed calls
/// Header, change and body results are handed to a closure as a ``ProviderStream``, valid only
/// inside the closure. The provider produces elements as the closure reads them
/// (back-pressure). A stream that cannot deliver everything throws after the elements it did
/// deliver; it never ends silently. What it delivered is correct but incomplete; to continue:
/// - headers: fetch the requested UIDs minus the UIDs delivered (see
///   ``fetchHeaders(in:validity:uids:options:_:)``);
/// - changes: call again with the same sync point (elements replace, so repeats are harmless);
/// - bodies: fetch the body again from its start.
///
/// Leaving the closure before the stream ended may end the session: IMAP closes the connection
/// when a response is left half-read (changes and bodies). Header fetches, in either order, hold
/// nothing open between batches, so leaving one early keeps the session usable. Check
/// ``isUsable``. Errors thrown by the closure itself are rethrown unchanged.
///
/// ## Errors
/// Every error thrown is a ``MailProviderError`` (other than the closure's own errors).
public protocol MailProviderSession: Sendable {
  /// Whether the session can still be used (it has not ended).
  var isUsable: Bool { get }

  /// Every mailbox of the account, including ones that hold no messages themselves (see
  /// ``ProviderMailbox/isSelectable``), with their roles and hierarchy. The inbox is listed
  /// exactly once.
  func listMailboxes() async throws -> [ProviderMailbox]

  /// The current state of a mailbox: its validity, change cursor, message count and next UID.
  ///
  /// Always asks the server (the result is fresh). Compare ``MailboxStatus/validity`` with the
  /// stored one before using stored UIDs.
  ///
  /// - Throws: ``MailProviderError/Kind/mailboxNotFound`` among others.
  func status(of mailbox: String) async throws -> MailboxStatus

  /// Every message UID currently in the mailbox.
  ///
  /// - Throws: ``MailProviderError/Kind/mailboxReset`` when the mailbox's validity is no longer
  ///   `validity`, among others.
  func messageUIDs(in mailbox: String, validity: MailboxValidity) async throws -> MessageUIDSet

  /// Streams the headers of the messages in `uids` that exist, in batches.
  ///
  /// UIDs that do not exist are skipped. Every batch holds between 1 and
  /// ``HeaderFetchOptions/batchSize`` headers, sorted in the order of
  /// ``HeaderFetchOptions/order`` within and across batches, whatever order the server answers
  /// in. A message is delivered at most once per call. Messages that arrive after the call
  /// started may be left out; find them with a later call.
  ///
  /// The cost follows the request, not the mailbox: a provider may first find out which of
  /// `uids` exist, but it looks only among `uids` (for a very scattered set, among the UIDs
  /// between its lowest and highest). Fetching the few UIDs above the highest known one is cheap
  /// in a mailbox of any size.
  ///
  /// Batches are all or nothing. When a fetch fails partway through a batch, nothing of that
  /// batch is delivered and the stream throws at once; what was delivered before the error is a
  /// whole number of batches. Leaving the closure after any batch keeps the session usable.
  ///
  /// **Resuming.** After an error, or after leaving the closure early, the messages still to
  /// fetch are exactly `uids` minus the UIDs delivered. This is the only resume rule: compute
  /// the rest from the set of UIDs delivered, never from the last UID received.
  ///
  /// **A message too large or unreadable.** When a message's header cannot be taken in full
  /// (the server's response for it is too large for the provider's limits, or one the provider
  /// cannot read, such as a MIME structure of thousands of parts that any sender can produce),
  /// the stream throws ``MailProviderError/Kind/messageTooLarge`` and delivers nothing of that
  /// message's batch (for IMAP the session has then ended). This kind always concerns one
  /// message's header, never anything else. ``MailProviderError/uid`` names that message, a UID
  /// of the failed batch, with one exception: it is `nil` when the batch holds more than one
  /// message and the provider cannot tell which of them it was (an IMAP server may send the
  /// oversized data before the message's UID). For a batch of one message it is never `nil`, so
  /// never with a ``HeaderFetchOptions/batchSize`` of 1. Below, "too large" means either.
  ///
  /// To recover, keep two sets across attempts: `delivered`, every UID that any attempt
  /// delivered, and `tooLarge`, every UID that an error named. Each attempt runs on a usable
  /// session (open a new one when the error ended the session) and fetches `remaining`: `uids`
  /// minus `delivered` minus `tooLarge`.
  /// 1. After a too-large error with `uid` set: add `uid` to `tooLarge`, then fetch `remaining`
  ///    with the original options.
  /// 2. After a too-large error with `uid` `nil`: fetch `remaining` with the original order and
  ///    detail but a batch size of 1. Every batch is then one message, so a too-large error in
  ///    this attempt names its message: continue with step 1, at the original batch size. You
  ///    may also stop this attempt (leave the closure) as soon as it has delivered as many
  ///    messages as the original batch size without such an error, and continue by fetching
  ///    `remaining` with the original options. That attempt need not have reached the failed
  ///    batch (newest first, messages that arrived since the failure come before it), and the
  ///    failed batch's too-large message may have been removed meanwhile; either way `delivered`
  ///    has grown by a whole batch, so the next attempt has less to fetch. Reading it to its end
  ///    instead completes the fetch as well. If an attempt in batches of 1 ends with an error
  ///    other than too large (for example ``MailProviderError/Kind/transient``), the next attempt
  ///    may use either batch size; use the original one (a too-large error in that attempt is
  ///    handled by step 1 or 2 again).
  /// 3. Once an attempt ends without a too-large error, every requested message that exists has
  ///    been delivered except those in `tooLarge`: fetch those with
  ///    ``HeaderFetchOptions/Detail/minimal``, which asks for nothing whose size or form the
  ///    message's sender controls. A too-large error there means the provider cannot read
  ///    anything of the message (a server that sends unreadable data): the same steps apply,
  ///    with the messages it names left out (they cannot be fetched).
  ///
  /// Every too-large error either names a message, which no later attempt requests, or is
  /// followed by an attempt in batches of 1, which names a message, adds the original batch
  /// size of messages to `delivered`, or completes the fetch. So recovery ends. But every such
  /// error ends the session, and a server that sends unreadable data for every message names
  /// each of them in turn, so callers should cap the errors they recover from in one fetch and
  /// try the rest later. Other errors during recovery are handled as usual (for example, retry
  /// later); the two sets stay valid.
  ///
  /// - Parameters:
  ///   - mailbox: The mailbox's path.
  ///   - validity: The validity `uids` belong to.
  ///   - uids: The messages wanted; ``MessageUIDSet/all`` for every message.
  ///   - options: Order, batch size and detail.
  ///   - body: Reads the stream; its result is returned.
  nonisolated(nonsending) func fetchHeaders<Result>(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet,
    options: HeaderFetchOptions,
    _ body: (ProviderStream<[MessageHeader]>) async throws -> Result
  ) async throws -> Result

  /// Streams what changed in the mailbox since `since`, for the messages in `known` (the UIDs
  /// the caller holds): their flags, and which of them were removed.
  ///
  /// - A ``MessageChange/flags(uid:flags:keywords:)`` element gives a message's complete
  ///   current flags (replace, do not merge). It may be reported for a message whose flags did
  ///   not change.
  /// - A ``MessageChange/removed(_:)`` element names messages of `known` that no longer exist.
  /// - Every element concerns UIDs of `known` only; new messages are not reported here (fetch
  ///   UIDs above the highest known one with
  ///   ``fetchHeaders(in:validity:uids:options:_:)``). The order of elements is unspecified.
  ///
  /// How it is computed is the provider's business, and the cost differs:
  /// - with a cursor (``SyncPoint/cursor``) and a backend that keeps change history (IMAP
  ///   QRESYNC), only what changed is transferred;
  /// - with a cursor but no removal history (IMAP CONDSTORE without QRESYNC), changed flags are
  ///   transferred, and removals are found by listing every UID;
  /// - without a cursor, or when the mailbox keeps none (``MailboxStatus/changeCursor`` is
  ///   `nil`), the **fallback**: every UID is listed and the flags of every known message are
  ///   reported.
  ///
  /// After applying everything the stream delivered, save the ``MailboxStatus/syncPoint`` of a
  /// ``status(of:)`` taken *before* this call: changes made in between are then reported again
  /// next time, which is harmless because flag elements replace.
  ///
  /// - Throws: ``MailProviderError/Kind/mailboxReset`` when the mailbox's validity is no longer
  ///   `since.validity`, or the backend cannot report changes since that cursor.
  nonisolated(nonsending) func fetchChanges<Result>(
    in mailbox: String, since: SyncPoint, known: MessageUIDSet,
    _ body: (ProviderStream<MessageChange>) async throws -> Result
  ) async throws -> Result

  /// Streams one message's complete raw content (RFC 5322 bytes) in chunks, without marking it
  /// as read.
  ///
  /// The stream throws ``MailProviderError/Kind/messageNotFound`` when the message does not
  /// exist (any more). The body has no size limit: it is streamed, whatever its size (and
  /// whatever size its header declared). It throws ``MailProviderError/Kind/messageTooLarge``,
  /// naming the message, when the response that carries the body cannot be taken (for IMAP, an
  /// element of it is over the provider's response size limit, such as a body the server sends
  /// as a quoted string rather than a literal); the session has then ended, and asking again
  /// gets the same answer. Only when the provider knows the response is that message's own: one
  /// it cannot tell (an oversized response before the message's UID) is
  /// ``MailProviderError/Kind/permanent``.
  nonisolated(nonsending) func fetchBody<Result>(
    in mailbox: String, validity: MailboxValidity, uid: UInt32,
    _ body: (ProviderStream<Data>) async throws -> Result
  ) async throws -> Result

  // MARK: Changing messages

  /// What the backend can do when it changes messages: how it moves them, and whether it can
  /// remove chosen messages for good. Known once the session is open; it does not change.
  var writeSupport: WriteSupport { get }

  /// Adds and removes flags and keywords of the messages in `uids`, leaving every other flag
  /// and keyword as it is.
  ///
  /// UIDs that do not exist (any more) are skipped: nothing is done to them and nothing is
  /// thrown, so repeating a change is harmless. An empty `uids` or an empty `change` does
  /// nothing and contacts no server.
  ///
  /// - Throws: ``MailProviderError/Kind/invalidRequest`` (nothing sent) when `change` adds and
  ///   removes the same flag or keyword, or names a keyword the backend cannot represent;
  ///   ``MailProviderError/Kind/mailboxReset`` (nothing changed) when the mailbox's validity is
  ///   no longer `validity`; ``MailProviderError/Kind/permanent`` when the server refuses the
  ///   change (for example a mailbox it opens read-only); others as for every call. See
  ///   ``MailProviderError/mailbox`` for which mailbox a
  ///   ``MailProviderError/Kind/mailboxNotFound`` concerns.
  func changeFlags(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, _ change: FlagEdit
  ) async throws

  /// Moves the messages in `uids` to the mailbox `target`, and reports their new UIDs when the
  /// backend does (see ``NewUIDs``).
  ///
  /// How depends on ``writeSupport``: in one step, or as a copy followed by a removal from the
  /// source of only the messages the backend named as copied (see ``NewUIDs``). When it names
  /// none, the move leaves the source untouched and says so (``MoveResult/Sources/untouched``):
  /// a message is never removed from the source without proof that it is in the target. UIDs
  /// that do not exist are skipped. An empty `uids` does nothing.
  ///
  /// **Lost answers.** When the call throws, any part of it may have happened on the server.
  /// With ``WriteSupport/Move/singleStep``, each message is either moved or still in the
  /// source. With ``WriteSupport/Move/copyThenRemove`` a message may be in both; a caller that
  /// must save progress between the steps takes them itself with
  /// ``copyMessages(in:validity:uids:to:)`` and ``removeMessages(in:validity:uids:)``.
  ///
  /// - Throws: ``MailProviderError/Kind/invalidRequest`` when `target` is `mailbox`;
  ///   ``MailProviderError/Kind/mailboxReset`` (nothing changed) when the source's validity is
  ///   no longer `validity`; ``MailProviderError/Kind/mailboxNotFound`` with
  ///   ``MailProviderError/mailbox`` naming the source or the target when either does not exist;
  ///   ``MailProviderError/Kind/permanent`` when the server refuses (a read-only mailbox, over
  ///   quota); others as for every call.
  func moveMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> MoveResult

  /// Copies the messages in `uids` to the mailbox `target`, leaving the source untouched, and
  /// reports the copies' UIDs when the backend does: the first step of a move taken step by
  /// step (see ``WriteSupport/Move/copyThenRemove``). UIDs that do not exist are skipped. An
  /// empty `uids` does nothing.
  ///
  /// A call that throws may still have copied some or all of the messages.
  ///
  /// - Throws: As ``moveMessages(in:validity:uids:to:)``.
  func copyMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> NewUIDs

  /// Removes the messages in `uids` for good, and only them: the second step of a move taken
  /// step by step, or the end of a message's life (deleting it from the trash).
  ///
  /// UIDs that do not exist are skipped, so repeating a removal is harmless. An empty `uids`
  /// does nothing.
  ///
  /// When the backend cannot remove chosen messages (``WriteSupport/removesChosenMessages`` is
  /// `false`), the messages are marked deleted (``MailModel/MessageFlags/deleted``) and the call
  /// throws ``MailProviderError/Kind/unsupported``: they stay in the mailbox, marked, rather
  /// than removing other clients' deleted messages with them. Such a failure still changed the
  /// server: the messages are now marked deleted, and a later copy or move of them carries that
  /// mark into the target (remove it first with ``changeFlags(in:validity:uids:_:)`` when that
  /// matters).
  ///
  /// - Throws: ``MailProviderError/Kind/mailboxReset`` (nothing changed) when the mailbox's
  ///   validity is no longer `validity`; ``MailProviderError/Kind/unsupported`` as above;
  ///   ``MailProviderError/Kind/permanent`` when the server refuses; others as for every call.
  func removeMessages(in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet)
    async throws

  // MARK: Adding a message

  /// Adds the message in `file` to `mailbox` (for example the copy of a sent message in Sent,
  /// 0026), with `flags` and, when given, `receivedDate` as its received date (the server's
  /// date for it, to the second); without one the backend uses the time it adds it. The file is
  /// read while it is sent, never held whole, and must not change until the call returns.
  ///
  /// Nothing is checked or opened first: the mailbox does not need a validity, and adding the
  /// same file twice adds two messages.
  ///
  /// - Returns: The new message's UID with the mailbox's validity, when the backend names it
  ///   (``NewUID/reported(validity:uid:)``), else ``NewUID/notReported``.
  /// - Throws: ``MailProviderError/Kind/invalidRequest`` (nothing sent) for an empty or
  ///   unreadable file or a date the backend cannot carry;
  ///   ``MailProviderError/Kind/mailboxNotFound`` (naming the mailbox) when it does not exist;
  ///   ``MailProviderError/Kind/permanent`` when the server refuses (over quota, a mailbox that
  ///   holds no messages); others as for every call. A refusal that comes while the message is
  ///   being sent ends the session (``MailProviderError/sessionEnded``), as IMAP cannot go on in
  ///   the middle of a message. After an error with the session ended and no refusal, the message
  ///   may or may not have been added.
  func appendMessage(from file: URL, to mailbox: String, flags: MessageFlags, receivedDate: Date?)
    async throws -> NewUID

  /// Ends the session: signs out politely when possible, otherwise closes at once (aborting a
  /// running operation). Never throws; calling it twice is harmless.
  func close() async
}

/// How ``MailProviderSession/fetchHeaders(in:validity:uids:options:_:)`` delivers headers.
public struct HeaderFetchOptions: Hashable, Sendable {
  /// The order of the messages.
  public enum Order: Hashable, Sendable {
    /// Lowest UID first (oldest arrivals first), for new messages (the UIDs above the highest
    /// known).
    case ascending
    /// Highest UID first (newest arrivals first), for a first synchronisation that should show
    /// recent mail early.
    case newestFirst
  }

  /// How much of each header to fetch.
  public enum Detail: Hashable, Sendable {
    /// Everything ``MailModel/MessageHeader`` holds.
    case full
    /// UID, flags, keywords, received date and size only: for a message whose full header
    /// cannot be taken (``MailProviderError/Kind/messageTooLarge``), so it can still be stored.
    /// The server sets all of these, so their size and form do not depend on the message's
    /// sender.
    case minimal
  }

  /// The order of the messages, within and across batches.
  public var order: Order
  /// The largest number of headers in one batch (at least 1).
  public var batchSize: Int
  /// How much of each header to fetch.
  public var detail: Detail

  /// Creates options. The defaults suit a first synchronisation: newest first, 500 per batch,
  /// full headers.
  public init(order: Order = .newestFirst, batchSize: Int = 500, detail: Detail = .full) {
    self.order = order
    self.batchSize = max(batchSize, 1)
    self.detail = detail
  }
}

/// One change from ``MailProviderSession/fetchChanges(in:since:known:_:)``.
public enum MessageChange: Hashable, Sendable {
  /// A message's complete current flags and keywords (replace the stored ones).
  case flags(uid: UInt32, flags: MessageFlags, keywords: Set<String>)
  /// Messages that no longer exist in the mailbox.
  case removed(MessageUIDSet)
}

/// A mailbox as a provider lists it.
public struct ProviderMailbox: Hashable, Sendable {
  /// Path, hierarchy delimiter and role, as the store keeps them. The inbox's path is always
  /// `INBOX`, whatever spelling the server uses.
  public var descriptor: MailboxDescriptor
  /// The path of the parent mailbox in the hierarchy, or `nil` for a top-level mailbox. The
  /// parent may itself be a mailbox that cannot hold messages.
  public var parentPath: String?
  /// Whether the mailbox can hold messages (and be opened). A mailbox that cannot exists only
  /// as a level of the hierarchy (IMAP `\Noselect`).
  public var isSelectable: Bool

  /// Creates a value.
  public init(descriptor: MailboxDescriptor, parentPath: String?, isSelectable: Bool) {
    self.descriptor = descriptor
    self.parentPath = parentPath
    self.isSelectable = isSelectable
  }

  /// The mailbox's path: its name in calls to the session.
  public var path: String { descriptor.path }
  /// The mailbox's role.
  public var role: MailboxRole { descriptor.role }
}
