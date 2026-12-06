import Foundation
import MailModel
import MailProvider
import Synchronization

/// An in-memory mail server for one account, behind the provider interface, for unit tests of
/// code that uses ``MailProvider/MailProvider`` (the sync engine).
///
/// Tests set up mailboxes and messages, change them between calls as another client would
/// (flags, removals, new mail, a validity reset), script failures, and read back the calls the
/// code under test made. ``FakeMailProvider`` opens sessions on it; sessions follow the
/// ``MailProvider/MailProviderSession`` contract (one operation at a time, validity checks,
/// newest-first batches, the change-cursor fallback, ended sessions).
///
/// Everything is synchronous and deterministic: no clocks, no network. Each instance is
/// independent; use one per account.
public final class FakeMailServer: Sendable {
  /// A call a session received, in order, for assertions.
  public enum Call: Hashable, Sendable {
    case openSession
    case listMailboxes
    case status(String)
    case messageUIDs(String)
    case fetchHeaders(String, uids: MessageUIDSet, options: HeaderFetchOptions)
    case fetchChanges(String, since: SyncPoint, known: MessageUIDSet)
    case fetchBody(String, uid: UInt32)
    case changeFlags(String, uids: MessageUIDSet, FlagEdit)
    case moveMessages(String, uids: MessageUIDSet, to: String)
    case copyMessages(String, uids: MessageUIDSet, to: String)
    case removeMessages(String, uids: MessageUIDSet)
    case appendMessage(String, flags: MessageFlags)
    case close
    /// A submission (provider-level: no session).
    case submit(SubmissionEnvelope)
    /// A check of the outgoing server (provider-level: no session).
    case checkOutgoingServer
  }

  /// An operation a scripted failure applies to.
  public enum Operation: Hashable, Sendable {
    case openSession
    case listMailboxes
    case status
    case messageUIDs
    case fetchHeaders
    case fetchChanges
    case fetchBody
    case changeFlags
    case moveMessages
    case copyMessages
    case removeMessages
    /// ``MailProvider/MailProviderSession/appendMessage(from:to:flags:receivedDate:)``: one
    /// step, adding the message (see ``loseAnswerNext(_:with:skippingCalls:)``).
    case appendMessage
    /// ``FakeMailProvider/submit(_:envelope:beforeCommitting:)``: only hangs and actions apply
    /// (outcomes are scripted with ``scriptSubmissionNext(_:server:handedOver:)``).
    case submit
    /// ``FakeMailProvider/checkOutgoingServer()``: only hangs and actions apply (failures are
    /// scripted with ``failOutgoingCheckNext(_:)``).
    case checkOutgoingServer
  }

  struct StoredMessage: Sendable {
    var header: MessageHeader
    var body: Data
    var modSequence: UInt64
  }

  struct MailboxState: Sendable {
    var info: ProviderMailbox
    var validity: UInt32
    var nextUID: UInt32 = 1
    var highestModSequence: UInt64 = 1
    var messages: [UInt32: StoredMessage] = [:]
    /// Removed UIDs with the mod-sequence of their removal.
    var removed: [(uid: UInt32, modSequence: UInt64)] = []
    /// Messages whose full header cannot be taken (too large, or unreadable), with how.
    var oversized: [UInt32: Unreadable] = [:]

    mutating func bump() -> UInt64 {
      highestModSequence += 1
      return highestModSequence
    }

    var uids: MessageUIDSet { MessageUIDSet(uids: messages.keys) }
  }

  /// How a server finds what changed since a change cursor, as the three IMAP strategies do.
  /// The provider contract makes them look the same to callers; only the cost differs.
  public enum ChangeDetection: Hashable, Sendable {
    /// A change cursor and a history of removals (IMAP QRESYNC): only what changed since the
    /// cursor is reported.
    case history
    /// A change cursor for flags but no history of removals (IMAP CONDSTORE without QRESYNC):
    /// changed flags are reported, and removals are found by comparing every UID.
    case flagHistory
    /// No change cursor (``MailProvider/MailboxStatus/changeCursor`` is `nil`): every known
    /// message's flags are reported, and removals are found by comparing every UID.
    case comparison
  }

  /// How a message's header cannot be taken (see ``makeHeaderUnreadable(uid:in:reportsUID:evenMinimal:)``).
  struct Unreadable: Sendable {
    /// Whether the error names the message in a batch of several messages.
    var reportsUID: Bool
    /// Whether minimal-detail fetches fail too.
    var evenMinimal: Bool
    /// The error's detail.
    var detail: String
  }

  /// What a scripted event does to the call it applies to.
  enum ScriptedAction: Sendable {
    case fail(MailProviderError)
    case hang
    case perform(@Sendable () -> Void)
  }

  struct ScriptedEvent: Sendable {
    var operation: Operation
    var afterElements: Int
    var skippingCalls: Int
    var action: ScriptedAction
  }

  struct State: Sendable {
    var order: [String] = []
    var mailboxes: [String: MailboxState] = [:]
    var changeDetection: ChangeDetection
    var nextValidity: UInt32 = 1_000
    var events: [ScriptedEvent] = []
    var calls: [Call] = []
    var hanging = 0
    var hangWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    var removalsMoveChangeCursor = true
    var reportsNextUID = true
    var leftOutOfNextHeaderFetch = MessageUIDSet()
    var holdingCloses = false
    var heldCloses: [CheckedContinuation<Void, Never>] = []
    var heldCloseWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    var listingOverride: [ProviderMailbox]?
    var writeSupport = WriteSupport(move: .singleStep, removesChosenMessages: true)
    var reportsNewUIDs = true
    var sending = SendingState()

    var supportsChangeCursors: Bool { changeDetection != .comparison }
  }

  let state: Mutex<State>

  /// The mailboxes a new server has by default: an inbox and the usual special mailboxes.
  public static let standardMailboxes: [ProviderMailbox] = [
    mailbox("INBOX", role: .inbox),
    mailbox("Sent", role: .sent),
    mailbox("Drafts", role: .drafts),
    mailbox("Trash", role: .trash),
    mailbox("Junk", role: .junk),
    mailbox("Archive", role: .archive),
  ]

  /// A mailbox description with `/` as the delimiter and the parent derived from the path.
  public static func mailbox(_ path: String, role: MailboxRole = .none, isSelectable: Bool = true)
    -> ProviderMailbox
  {
    let parent = path.range(of: "/", options: .backwards).map { String(path[..<$0.lowerBound]) }
    return ProviderMailbox(
      descriptor: MailboxDescriptor(path: path, delimiter: "/", role: role), parentPath: parent,
      isSelectable: isSelectable)
  }

  /// Creates a server with `mailboxes`, all empty.
  ///
  /// - Parameter supportsChangeCursors: Whether mailboxes keep a change history (like IMAP
  ///   QRESYNC). Without it, ``MailProvider/MailboxStatus/changeCursor`` is `nil` and changes
  ///   are found by the fallback (every UID and every flag).
  public init(
    mailboxes: [ProviderMailbox] = FakeMailServer.standardMailboxes,
    supportsChangeCursors: Bool = true
  ) {
    state = Mutex(State(changeDetection: supportsChangeCursors ? .history : .comparison))
    for mailbox in mailboxes { addMailbox(mailbox) }
  }

  // MARK: Setting up and changing the server

  /// Adds a mailbox (replacing one with the same path).
  public func addMailbox(_ mailbox: ProviderMailbox) {
    state.withLock { state in
      if state.mailboxes[mailbox.path] == nil { state.order.append(mailbox.path) }
      state.nextValidity += 1
      state.mailboxes[mailbox.path] = MailboxState(info: mailbox, validity: state.nextValidity)
    }
  }

  /// Deletes a mailbox and its messages.
  public func deleteMailbox(_ path: String) {
    state.withLock { state in
      state.mailboxes[path] = nil
      state.order.removeAll { $0 == path }
    }
  }

  /// Adds a message to a mailbox and returns its UID. `header.uid` is ignored: the server
  /// assigns the next UID. Without a `body`, a small one is made from the header.
  @discardableResult
  public func append(_ header: MessageHeader, body: Data? = nil, to path: String) -> UInt32 {
    state.withLock { state in
      guard var mailbox = state.mailboxes[path] else {
        preconditionFailure("FakeMailServer: no mailbox \(path)")
      }
      let uid = mailbox.nextUID
      mailbox.nextUID += 1
      var stored = header
      stored.uid = uid
      let modSequence = mailbox.bump()
      mailbox.messages[uid] = StoredMessage(
        header: stored, body: body ?? Self.defaultBody(stored), modSequence: modSequence)
      state.mailboxes[path] = mailbox
      return uid
    }
  }

  /// Adds `count` messages made by ``sampleHeader(_:)`` and returns their UIDs.
  @discardableResult
  public func appendMessages(_ count: Int, to path: String) -> [UInt32] {
    (0..<count).map { append(Self.sampleHeader($0 + 1), to: path) }
  }

  /// A simple header: subject "Message `index`", received `index` minutes after a fixed date.
  public static func sampleHeader(_ index: Int) -> MessageHeader {
    MessageHeader(
      uid: 1, messageIDHeader: "<m\(index)@example.test>", subject: "Message \(index)",
      from: [EmailAddress(name: "Sender", address: "sender@example.test")],
      to: [EmailAddress(address: "alice@example.test")],
      receivedDate: Date(timeIntervalSince1970: 1_780_000_000 + TimeInterval(index * 60)),
      size: 100)
  }

  /// Replaces a message's flags and keywords, as another client would.
  public func setFlags(
    _ flags: MessageFlags, keywords: Set<String> = [], uid: UInt32, in path: String
  ) {
    state.withLock { state in
      guard var mailbox = state.mailboxes[path], mailbox.messages[uid] != nil else { return }
      let modSequence = mailbox.bump()
      mailbox.messages[uid]?.header.flags = flags
      mailbox.messages[uid]?.header.keywords = keywords
      mailbox.messages[uid]?.modSequence = modSequence
      state.mailboxes[path] = mailbox
    }
  }

  /// Removes messages (expunge). UIDs that do not exist are ignored.
  public func remove(_ uids: MessageUIDSet, from path: String) {
    state.withLock { state in
      guard var mailbox = state.mailboxes[path] else { return }
      for uid in mailbox.uids.intersection(uids).ascending {
        mailbox.messages[uid] = nil
        let modSequence =
          state.removalsMoveChangeCursor ? mailbox.bump() : mailbox.highestModSequence
        mailbox.removed.append((uid, modSequence))
      }
      state.mailboxes[path] = mailbox
    }
  }

  /// Gives a mailbox a new validity and renumbers its messages from UID 1 (in their old
  /// order), as a server does when it rebuilds a mailbox. The change history is lost.
  public func resetValidity(of path: String) {
    state.withLock { state in
      guard var mailbox = state.mailboxes[path] else { return }
      state.nextValidity += 1
      mailbox.validity = state.nextValidity
      var renumbered: [UInt32: StoredMessage] = [:]
      var next: UInt32 = 1
      for uid in mailbox.messages.keys.sorted() {
        var message = mailbox.messages[uid]!
        message.header.uid = next
        renumbered[next] = message
        next += 1
      }
      mailbox.messages = renumbered
      mailbox.nextUID = next
      mailbox.removed = []
      state.mailboxes[path] = mailbox
    }
  }

  /// Makes a message's full header too large for the provider's limits, as a real server's
  /// message with thousands of recipients is: a full-detail header fetch whose batch holds it
  /// throws ``MailProvider/MailProviderError/Kind/messageTooLarge``, delivers nothing of that
  /// batch, and ends the session. Minimal-detail fetches are not affected.
  ///
  /// - Parameter reportsUID: Whether the error names the message
  ///   (``MailProvider/MailProviderError/uid``). With `false`, it names the message only when
  ///   the batch holds that one message, and is `nil` otherwise, as with an IMAP server that
  ///   sends the oversized data before the message's UID.
  public func makeHeaderTooLarge(uid: UInt32, in path: String, reportsUID: Bool = true) {
    state.withLock {
      $0.mailboxes[path]?.oversized[uid] = Unreadable(
        reportsUID: reportsUID, evenMinimal: false, detail: "the header of a message is too large")
    }
  }

  /// Makes a message's full header unreadable for the provider, as a real server's response is
  /// when the IMAP parser cannot read it (a MIME structure of thousands of parts): like
  /// ``makeHeaderTooLarge(uid:in:reportsUID:)``, a full-detail header fetch whose batch holds it
  /// throws ``MailProvider/MailProviderError/Kind/messageTooLarge``, delivers nothing of that
  /// batch, and ends the session.
  ///
  /// - Parameters:
  ///   - reportsUID: Whether the error names the message in a batch of several messages (see
  ///     ``makeHeaderTooLarge(uid:in:reportsUID:)``).
  ///   - evenMinimal: Whether minimal-detail fetches fail the same way, as with a server that
  ///     sends unreadable data even for a message's UID, flags, date and size. Without it they
  ///     are not affected.
  public func makeHeaderUnreadable(
    uid: UInt32, in path: String, reportsUID: Bool = true, evenMinimal: Bool = false
  ) {
    state.withLock {
      $0.mailboxes[path]?.oversized[uid] = Unreadable(
        reportsUID: reportsUID, evenMinimal: evenMinimal,
        detail: "the server's data for a message cannot be read")
    }
  }

  /// Turns the change history on (``ChangeDetection/history``) or off
  /// (``ChangeDetection/comparison``) for every mailbox.
  public func setSupportsChangeCursors(_ supported: Bool) {
    setChangeDetection(supported ? .history : .comparison)
  }

  /// Chooses how every mailbox finds changes since a cursor.
  public func setChangeDetection(_ detection: ChangeDetection) {
    state.withLock { $0.changeDetection = detection }
  }

  /// Chooses whether removing a message moves the mailbox's change cursor (the default).
  ///
  /// With `false`, the server behaves like an IMAP server with CONDSTORE but without QRESYNC,
  /// which is not required to raise the highest mod-sequence on expunge: after a removal the
  /// status shows the same change cursor and next UID, and only the message count tells that
  /// something changed. Meant for ``ChangeDetection/flagHistory``, which finds removals by
  /// comparing every UID; with ``ChangeDetection/history`` such a removal would never be
  /// reported, which is not a server that exists.
  public func setRemovalsMoveChangeCursor(_ moves: Bool) {
    state.withLock { $0.removalsMoveChangeCursor = moves }
  }

  /// Chooses whether ``MailProvider/MailboxStatus/nextUID`` is reported (the default) or `nil`,
  /// as for a backend that cannot tell which UID it assigns next.
  public func setReportsNextUID(_ reports: Bool) {
    state.withLock { $0.reportsNextUID = reports }
  }

  /// Makes every mailbox listing return `listing` instead of the server's mailboxes, until
  /// called again with `nil`, as a server in the middle of maintenance may return an odd
  /// listing (without the inbox, or empty) while its mailboxes are all still there. Nothing
  /// else changes: the mailboxes can still be opened and fetched.
  public func overrideListing(_ listing: [ProviderMailbox]?) {
    state.withLock { $0.listingOverride = listing }
  }

  /// Leaves `uids` out of the next header fetch whose request includes any of them, as a
  /// provider may leave out messages that arrived after the call started: the fetch delivers
  /// the other requested messages and ends normally. Use it only for messages that a test
  /// treats as having arrived during that call (for example the lower of two messages that
  /// arrived during it); leaving out one that existed when the call started breaks the
  /// provider contract.
  public func leaveOutOfNextHeaderFetch(_ uids: MessageUIDSet) {
    state.withLock { $0.leftOutOfNextHeaderFetch = $0.leftOutOfNextHeaderFetch.union(uids) }
  }

  // MARK: Slow sign-outs

  /// Makes every session's ``MailProvider/MailProviderSession/close()`` wait, from now on,
  /// until ``releaseCloses()``, as a server that is slow to answer a sign-out does. The call is
  /// recorded at once; the session ends when the close is released. Cancelling the closing
  /// task does not end the wait (`close()` cannot fail).
  public func holdCloses() {
    state.withLock { $0.holdingCloses = true }
  }

  /// Lets every held close finish, and closes from now on finish at once.
  public func releaseCloses() {
    let held = state.withLock { state in
      state.holdingCloses = false
      defer { state.heldCloses = [] }
      return state.heldCloses
    }
    for continuation in held { continuation.resume() }
  }

  /// The number of closes waiting right now (see ``holdCloses()``).
  public var heldCloses: Int { state.withLock { $0.heldCloses.count } }

  /// Returns once at least `count` closes wait at the same time (see ``holdCloses()``).
  public func waitForHeldCloses(_ count: Int = 1) async {
    await withCheckedContinuation { continuation in
      let ready = state.withLock { state -> Bool in
        if state.heldCloses.count >= count { return true }
        state.heldCloseWaiters.append((count, continuation))
        return false
      }
      if ready { continuation.resume() }
    }
  }

  /// Takes the UIDs to leave out of a header fetch of `uids` (see
  /// ``leaveOutOfNextHeaderFetch(_:)``).
  func takeLeftOut(_ uids: MessageUIDSet) -> MessageUIDSet {
    state.withLock { state in
      guard !state.leftOutOfNextHeaderFetch.intersection(uids).isEmpty else {
        return MessageUIDSet()
      }
      defer { state.leftOutOfNextHeaderFetch = MessageUIDSet() }
      return state.leftOutOfNextHeaderFetch
    }
  }

  /// Waits while closes are held (see ``holdCloses()``).
  func passCloseGate() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let ready = state.withLock { state -> [CheckedContinuation<Void, Never>]? in
        guard state.holdingCloses else { return nil }
        state.heldCloses.append(continuation)
        let count = state.heldCloses.count
        let ready = state.heldCloseWaiters.filter { $0.count <= count }.map(\.continuation)
        state.heldCloseWaiters.removeAll { $0.count <= count }
        return ready
      }
      guard let ready else {
        continuation.resume()
        return
      }
      for waiter in ready { waiter.resume() }
    }
  }

  // MARK: Scripted events

  /// Makes the next call of `operation` fail with `error`: at once when `afterElements` is 0,
  /// otherwise its stream throws after delivering that many elements (batches for headers,
  /// changes, or body chunks). For an operation that changes messages, `afterElements` counts
  /// its steps instead, which take effect on the server before the failure (see
  /// ``loseAnswerNext(_:with:skippingCalls:)``). The failure stands for anything that goes wrong while the next
  /// element is being produced, a connection dropped halfway through a batch included: as with
  /// the IMAP provider, nothing of that element is delivered. When `error.sessionEnded` is set,
  /// the session ends as a real one would.
  ///
  /// Scripted events (failures, ``hangNext(_:afterElements:skippingCalls:)`` and
  /// ``performDuring(_:afterElements:skippingCalls:_:)``) are used once, in the order they were
  /// added; a call takes at most one. With `skippingCalls`, the event lets that many calls of
  /// `operation` pass untouched first.
  public func failNext(
    _ operation: Operation, with error: MailProviderError, afterElements: Int = 0,
    skippingCalls: Int = 0
  ) {
    script(operation, afterElements, skippingCalls, .fail(error))
  }

  /// Makes the next call of `operation` hang (at once, or its stream after `afterElements`
  /// elements) until the calling task is cancelled, as a server that stops answering does. It
  /// then throws ``MailProvider/MailProviderError/Kind/cancelled`` and ends the session, as a
  /// provider does when a running call is cancelled. See ``failNext(_:with:afterElements:skippingCalls:)``
  /// for how scripted events are used.
  public func hangNext(_ operation: Operation, afterElements: Int = 0, skippingCalls: Int = 0) {
    script(operation, afterElements, skippingCalls, .hang)
  }

  /// Runs `action` once during the next call of `operation`: at its start when `afterElements`
  /// is 0, otherwise once its stream has delivered that many elements, before it produces the
  /// next one. The call then goes on normally. `action` runs on the calling task, without any
  /// lock held, so it may change the server (new mail, removals) as another client would while
  /// the call runs, or cancel the calling task (`withUnsafeCurrentTask { $0?.cancel() }`), as a
  /// process being stopped would. See ``failNext(_:with:afterElements:skippingCalls:)`` for how
  /// scripted events are used.
  public func performDuring(
    _ operation: Operation, afterElements: Int = 0, skippingCalls: Int = 0,
    _ action: @escaping @Sendable () -> Void
  ) {
    script(operation, afterElements, skippingCalls, .perform(action))
  }

  private func script(
    _ operation: Operation, _ afterElements: Int, _ skippingCalls: Int, _ action: ScriptedAction
  ) {
    state.withLock {
      $0.events.append(
        ScriptedEvent(
          operation: operation, afterElements: afterElements, skippingCalls: skippingCalls,
          action: action))
    }
  }

  /// Makes the next call of `operation` (one that changes messages) do all its work on the
  /// server, then throw `error`, as when the connection drops before the answer arrives: the
  /// caller cannot tell whether anything happened.
  ///
  /// To fail between the steps of such an operation, use
  /// ``failNext(_:with:afterElements:skippingCalls:)`` with `afterElements` counting the steps
  /// done before the failure:
  /// - ``Operation/changeFlags``: adding (when the change adds), then removing (when it
  ///   removes);
  /// - ``Operation/moveMessages`` of kind ``MailProvider/WriteSupport/Move/singleStep``: the
  ///   move; of kind ``MailProvider/WriteSupport/Move/copyThenRemove``: the copy, marking the
  ///   sources deleted, then removing them (the last two only when the copy reports new UIDs);
  /// - ``Operation/copyMessages``: the copy;
  /// - ``Operation/removeMessages``: marking deleted, then removing (when the server removes
  ///   chosen messages).
  ///
  /// A number at or above the number of steps loses the answer, as this method does.
  public func loseAnswerNext(
    _ operation: Operation,
    with error: MailProviderError = MailProviderError(
      .transient, "the connection was closed before the answer arrived", sessionEnded: true),
    skippingCalls: Int = 0
  ) {
    script(operation, Int.max, skippingCalls, .fail(error))
  }

  /// The number of calls hanging right now (see ``hangNext(_:afterElements:skippingCalls:)``).
  public var hangingCalls: Int { state.withLock { $0.hanging } }

  /// Returns once at least `count` calls hang at the same time.
  public func waitForHangingCalls(_ count: Int = 1) async {
    await withCheckedContinuation { continuation in
      let ready = state.withLock { state -> Bool in
        if state.hanging >= count { return true }
        state.hangWaiters.append((count, continuation))
        return false
      }
      if ready { continuation.resume() }
    }
  }

  // MARK: Reading the server

  /// The calls sessions received so far, in order.
  public var calls: [Call] { state.withLock { $0.calls } }

  /// The mailboxes, in the order they were added.
  public var mailboxes: [ProviderMailbox] { mailboxList }

  /// The UIDs of a mailbox's messages.
  public func uids(in path: String) -> MessageUIDSet {
    state.withLock { $0.mailboxes[path]?.uids ?? MessageUIDSet() }
  }

  /// A message's stored header (with its current flags), or `nil`.
  public func header(uid: UInt32, in path: String) -> MessageHeader? {
    state.withLock { $0.mailboxes[path]?.messages[uid]?.header }
  }

  /// A message's raw content, as ``MailProvider/MailProviderSession/fetchBody(in:validity:uid:_:)``
  /// streams it, or `nil`.
  public func body(uid: UInt32, in path: String) -> Data? {
    state.withLock { $0.mailboxes[path]?.messages[uid]?.body }
  }

  /// The status a session would report for a mailbox, or `nil` when it does not exist.
  public func status(of path: String) -> MailboxStatus? {
    state.withLock { state in state.mailboxes[path].map { Self.status($0, state) } }
  }

  // MARK: Internals for sessions

  static func status(_ mailbox: MailboxState, _ state: State) -> MailboxStatus {
    MailboxStatus(
      path: mailbox.info.path, validity: MailboxValidity(uidValidity: mailbox.validity),
      changeCursor: state.supportsChangeCursors
        ? ChangeCursor(modSequence: mailbox.highestModSequence) : nil,
      messageCount: mailbox.messages.count, nextUID: state.reportsNextUID ? mailbox.nextUID : nil)
  }

  static func defaultBody(_ header: MessageHeader) -> Data {
    Data(
      ("Subject: \(header.subject ?? "")\r\nMessage-ID: \(header.messageIDHeader ?? "")\r\n\r\n"
        + "Body of UID \(header.uid).\r\n").utf8)
  }

  /// Records a call and takes the first scripted event for `operation`, if any is due.
  func record(_ call: Call, _ operation: Operation) -> ScriptedEvent? {
    state.withLock { state in
      state.calls.append(call)
      guard let index = state.events.firstIndex(where: { $0.operation == operation }) else {
        return nil
      }
      if state.events[index].skippingCalls > 0 {
        state.events[index].skippingCalls -= 1
        return nil
      }
      return state.events.remove(at: index)
    }
  }

  /// Hangs until the calling task is cancelled, then throws the error a provider throws for a
  /// cancelled call.
  func hang() async throws -> Never {
    let ready = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      state.hanging += 1
      let hanging = state.hanging
      let ready = state.hangWaiters.filter { $0.count <= hanging }.map(\.continuation)
      state.hangWaiters.removeAll { $0.count <= hanging }
      return ready
    }
    for continuation in ready { continuation.resume() }
    // An AsyncStream that never yields: iterating it returns once the task is cancelled.
    let (never, continuation) = AsyncStream<Void>.makeStream()
    for await _ in never {}
    continuation.finish()
    state.withLock { $0.hanging -= 1 }
    throw MailProviderError(.cancelled, "the call was cancelled", sessionEnded: true)
  }

  /// Runs `body` with the mailbox at `path` (inbox spelling normalised), or throws
  /// ``MailProvider/MailProviderError/Kind/mailboxNotFound``.
  func withMailbox<T>(_ path: String, _ body: (MailboxState, State) throws -> T) throws -> T {
    let path = path.uppercased() == "INBOX" ? "INBOX" : path
    return try state.withLock { state in
      guard let mailbox = state.mailboxes[path] else {
        throw MailProviderError(.mailboxNotFound, "no mailbox \(path)", sessionEnded: false)
      }
      guard mailbox.info.isSelectable else {
        throw MailProviderError(
          .permanent, "the mailbox \(path) cannot be opened", sessionEnded: false)
      }
      return try body(mailbox, state)
    }
  }

  /// The mailboxes in the order they were added.
  var mailboxList: [ProviderMailbox] {
    state.withLock { state in state.order.compactMap { state.mailboxes[$0]?.info } }
  }

  /// What a listing returns: the mailboxes, or the listing set with ``overrideListing(_:)``.
  var listing: [ProviderMailbox] {
    state.withLock { state in
      state.listingOverride ?? state.order.compactMap { state.mailboxes[$0]?.info }
    }
  }
}
