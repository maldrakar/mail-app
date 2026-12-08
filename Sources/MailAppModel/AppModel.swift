import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailStore
import MailSync
import MailTrace
import Observation

/// The app's state: the local store, the accounts in it (every one of them, 0011), each
/// account's mailboxes and where its sync stands, and the message list of the selected mailbox.
///
/// The store is opened away from the main actor (``open()``), and every read of it runs away
/// from the main actor too: the accounts are read through the engine (an actor), mailboxes and
/// messages through the store's observations, which fetch on the store's own threads and hand
/// over the values. Nothing here blocks the main actor.
///
/// ## Sync
/// ``open()`` starts sync once the store is open, which takes the data directory's lock (0024).
/// When another process holds it (another copy of the app syncing the same container), sync is
/// not started: ``syncState`` says so, and the mail stored so far is still shown. Sync is tried
/// again every ``busyRetryInterval`` on the sync clock while it is busy (and at once by
/// ``startSync()``), so that the user's actions, which only the syncing process sends here,
/// are sent once the other process lets go.
///
/// ## The user's actions
/// Marking, flagging, moving and deleting (0020) change the store at once (the list shows the
/// change once the store's observation hands it over), and are sent by sync (see
/// `AppModel+Actions.swift`). Opening a message in the
/// reading view marks it read.
@MainActor
@Observable
public final class AppModel {
  /// Where opening the store stands.
  public enum StoreState: Hashable, Sendable {
    /// ``open()`` was not called yet.
    case closed
    /// The store is being opened.
    case opening
    /// The store is open and ``accounts`` lists its accounts.
    case open
    /// Opening or reading the store failed; ``open()`` tries again.
    case failed(String)
  }

  /// Where sync stands for the app as a whole; ``syncSummary(of:)`` tells it per account.
  public enum SyncState: Hashable, Sendable {
    /// Not started: the store is not open yet, or sync was stopped.
    case notStarted
    /// Being started.
    case starting
    /// Every account syncs.
    case running
    /// Another process syncs this store, so this one does not; the text says so.
    case busy(String)
    /// Sync could not be started for another reason; the text says why.
    case failed(String)
  }

  /// Where opening the store stands.
  public internal(set) var storeState = StoreState.closed
  /// The stored accounts, in the order they were added.
  public internal(set) var accounts: [Account] = []
  /// Where sync stands for the app as a whole.
  public private(set) var syncState = SyncState.notStarted
  /// Each account's mailboxes, for the sidebar, once read. An account's mailboxes appear with
  /// its first sync.
  public private(set) var mailboxes: [AccountID: [MailboxItem]] = [:]
  /// The selected mailbox, whose messages ``messageList`` shows.
  public private(set) var selectedMailboxID: MailboxID?
  /// The messages of the selected mailbox, or `nil` when none is selected.
  public private(set) var messageList: MessageList?
  /// The selected message, read for the reading view.
  public let reader: MessageReader
  /// Where sync stands for each account, as the engine last reported it.
  private(set) var syncStatus = SyncStatus()
  /// The question a delete waits for, if any (``confirmRemoval(_:)``, ``chooseTrash(_:for:)``,
  /// ``chooseRemovalForGood(for:)``, ``cancelPrompt()``).
  public internal(set) var prompt: ActionPrompt?
  /// Why the last action could not be recorded, until ``dismissActionFailure()``.
  public internal(set) var actionFailure: String?
  /// The user's actions that were undone (the server refused them, or their message or
  /// mailbox is gone), every account's, oldest first, each once, until dismissed
  /// (``dismissUndoneActions(_:)``).
  public internal(set) var undoneActions: [UndoneActionItem] = []
  /// Each account's drafts, the last saved first, messages that came back unsent among them.
  public internal(set) var drafts: [AccountID: [Draft]] = [:]
  /// Each account's outbox, kept Sent copies and Sent settings.
  public internal(set) var outboxes: [AccountID: OutboxModel] = [:]
  /// The open compose windows, by their identifier.
  public internal(set) var composers: [UUID: ComposeModel] = [:]
  /// Why a compose window could not be opened, or why closing one could not save its draft,
  /// until ``dismissComposeFailure()``.
  public internal(set) var composeFailure: String?
  /// The question the removal of an account waits for (``requestRemoval(of:)``).
  public internal(set) var accountPrompt: AccountPrompt?
  /// Why the last change of an account's settings or its removal failed, until dismissed.
  public internal(set) var accountFailure: String?
  /// How many actions have not ended yet. For tests.
  var actionsUnderWay = 0

  /// How long sync waits before it tries again to take a data directory that another process
  /// holds.
  public static let busyRetryInterval: TimeInterval = 30

  /// How many messages a page of a message list holds. Tests make it small.
  @ObservationIgnored var messagePageSize = MessageList.defaultPageSize

  @ObservationIgnored let environment: MailAppEnvironment
  @ObservationIgnored private(set) var engine: MailEngine?
  @ObservationIgnored private var opening: Task<MailEngine, any Error>?
  /// The sign-ins whose add is under way, from before the stored accounts are read until the
  /// add ends: a second add of the same sign-in is refused while the first runs.
  @ObservationIgnored private var signInsBeingAdded: Set<SignIn> = []
  /// Hands the engine's status over to ``syncStatus``.
  @ObservationIgnored private var statusTask: Task<Void, Never>?
  /// Hand each account's mailboxes over to ``mailboxes``, one task per account.
  @ObservationIgnored private var mailboxTasks: [AccountID: Task<Void, Never>] = [:]
  /// Whether the copies of opened attachments that an earlier run left were removed, once this
  /// model first held the store's lock.
  @ObservationIgnored private var removedLeftoverCopies = false
  /// Tries sync again while another process holds the data directory.
  @ObservationIgnored private var busyRetry: Task<Void, Never>?
  /// What the actions run on, once the store is open.
  @ObservationIgnored var actionEngine: ActionEngine?
  /// Hand each account's report of undone actions over to ``undoneActions``.
  @ObservationIgnored private var undoneTasks: [AccountID: Task<Void, Never>] = [:]
  /// Each account's report of undone actions, as last read.
  @ObservationIgnored private var undoneByAccount: [AccountID: [UndoneAction]] = [:]
  /// Entries dismissed here whose removal the report has not shown yet.
  @ObservationIgnored var dismissedUndone: Set<UndoneActionID> = []
  /// Whether `sidebar.shown` was marked: once, the first time every account has mailboxes.
  @ObservationIgnored private var markedSidebarShown = false
  /// The app's `launch` interval, until the launch ends (``LaunchEnd``).
  @ObservationIgnored private var launch: TraceInterval?
  /// Whether the first account's inbox was selected (``MailAppEnvironment/selectsFirstInbox``).
  @ObservationIgnored private var selectedFirstInbox = false
  /// The messages a delete under way is carrying out; another delete leaves them to it.
  @ObservationIgnored var messagesBeingDeleted: Set<MessageID> = []
  /// Hand each account's drafts over to ``drafts``, one task per account.
  @ObservationIgnored var draftTasks: [AccountID: Task<Void, Never>] = [:]

  /// How the app's `launch` interval ends: its end value.
  public enum LaunchEnd: Int, Sendable {
    /// Every account has its mailboxes in the sidebar (`sidebar.shown`).
    case sidebarShown = 0
    /// The store opened with no account: the sidebar offers to add one.
    case noAccount = 1
    /// The store, or an account's mailboxes, could not be read.
    case failed = 2
    /// The model went away first.
    case closed = 3
  }

  /// Creates the model; nothing is opened until ``open()``.
  ///
  /// - Parameters:
  ///   - environment: What the model runs on.
  ///   - launch: The app's `launch` interval, begun on `environment`'s tracer, which the model
  ///     ends once (``LaunchEnd``): when every account has its mailboxes (`sidebar.shown`), when
  ///     the store opens with no account, when the store or the mailboxes cannot be read, or
  ///     when the model goes away first. The app gives it to the first model it makes.
  public init(environment: MailAppEnvironment, launch: TraceInterval? = nil) {
    self.environment = environment
    self.launch = launch
    reader = MessageReader(
      copies: AttachmentCopies(root: environment.openedAttachmentsDirectory),
      tracer: environment.tracer)
  }

  /// Where the app's marks go (``MailAppEnvironment/tracer``); the views mark through it too.
  public var tracer: any Tracer { environment.tracer }

  /// Ends the `launch` interval, if it is open.
  private func endLaunch(_ end: LaunchEnd) {
    guard let launch else { return }
    self.launch = nil
    environment.tracer.end(launch, value: end.rawValue)
  }

  isolated deinit {
    endLaunch(.closed)
    statusTask?.cancel()
    busyRetry?.cancel()
    for task in mailboxTasks.values { task.cancel() }
    for task in undoneTasks.values { task.cancel() }
    for task in draftTasks.values { task.cancel() }
    for outbox in outboxes.values { outbox.stop() }
    for composer in composers.values { composer.stopAutosave() }
    messageList?.close()
    reader.show(nil)
  }

  /// Opens the store (once), lists its accounts and their mailboxes, and starts sync. Calls
  /// while it opens wait for the same open; after a failure, the next call tries again.
  ///
  /// The work runs in a task of its own, which a cancel of the caller (the window's task, when
  /// the window closes) does not reach: a cancelled read would show the store or sync as failed
  /// although nothing failed.
  public func open() async {
    await Task { await self.openAndStartSync() }.value
  }

  private func openAndStartSync() async {
    do {
      let engine = try await openedEngine()
      observeStatus(of: engine)
      try await reloadAccounts()
    } catch {
      storeState = .failed(AddAccountFailure(storing: error).message)
      endLaunch(.failed)
      return
    }
    if environment.startsSync, syncState == .notStarted { await startSync() }
  }

  /// Starts syncing every account, taking the data directory's lock. When another process
  /// holds it, ``syncState`` becomes ``SyncState/busy(_:)`` and nothing syncs; it is tried
  /// again every ``busyRetryInterval``, and at once by a call. Does nothing before the store is
  /// open, or while sync runs or starts.
  public func startSync() async {
    guard let engine else { return }
    switch syncState {
    case .starting, .running: return
    case .notStarted, .busy, .failed: break
    }
    busyRetry?.cancel()
    busyRetry = nil
    syncState = .starting
    do {
      try await engine.start()
      if !removedLeftoverCopies {
        // The lock is this copy of the app's now: what an earlier run left (one that did not
        // quit normally, or quit without the lock) is nobody's.
        removedLeftoverCopies = true
        await reader.copies.removeLeftoversAwayFromCaller()
      }
      syncState = .running
    } catch DataDirectoryLockError.busy {
      syncState = .busy(
        "Another copy of the app, or another program, is syncing this mail store, so this "
          + "window does not sync. It shows the mail stored so far, and tries again "
          + "every \(Int(Self.busyRetryInterval)) seconds.")
      retryWhileBusy()
    } catch let error as DataDirectoryLockError {
      syncState = .failed("Sync could not start: \(error.description).")
    } catch is CancellationError {
      // Nothing failed: the next open or Try Again starts it.
      syncState = .notStarted
    } catch {
      syncState = .failed("Sync could not start. \(AddAccountFailure(storing: error).message)")
    }
  }

  /// Tries sync again after ``busyRetryInterval`` on the sync clock, unless it started or was
  /// stopped meanwhile.
  private func retryWhileBusy() {
    let clock = environment.clock
    let deadline = clock.now.addingTimeInterval(Self.busyRetryInterval)
    busyRetry = Task { [weak self] in
      do {
        try await clock.sleep(until: deadline)
      } catch {
        return
      }
      guard let self, case .busy = syncState else { return }
      // Not cancelled by the start it makes.
      busyRetry = nil
      await startSync()
    }
  }

  /// Stops syncing, returns once every account has stopped, and releases the data directory's
  /// lock. ``startSync()`` starts again.
  public func stopSync() async {
    busyRetry?.cancel()
    busyRetry = nil
    guard let engine, syncState == .running else { return }
    await engine.stop()
    syncState = .notStarted
  }

  /// Where sync stands for `account`, for the sidebar.
  public func syncSummary(of account: AccountID) -> AccountSyncSummary {
    switch syncState {
    case .running:
      AccountSyncSummary(syncStatus.accounts[account] ?? AccountSyncStatus())
    case .notStarted, .starting, .busy, .failed:
      .notSyncing
    }
  }

  /// Selects a mailbox (or none) and shows its messages, newest first. Selecting the selected
  /// one again keeps its list as it is.
  public func selectMailbox(_ id: MailboxID?) {
    guard id != selectedMailboxID else { return }
    messageList?.close()
    messageList = nil
    reader.show(nil)
    selectedMailboxID = id
    guard let id, let engine,
      let item = mailboxes.values.lazy.flatMap({ $0 }).first(where: { $0.id == id })
    else { return }
    messageList = MessageList(
      database: engine.database, mailbox: item.mailbox, pageSize: messagePageSize,
      additionalCharsets: environment.additionalCharsets, tracer: environment.tracer)
  }

  /// Selects a message of the shown list (or none) and opens it in the reading view, which
  /// marks it read (``selectMessages(_:)``).
  public func selectMessage(_ id: MessageID?) {
    selectMessages(id.map { [$0] } ?? [])
  }

  /// Selects messages of the shown list. When exactly one is selected, the reading view shows
  /// it, and opening it there marks it read at once (the owner's choice, 0020): only when it
  /// was not the message shown already, so that a message the user marks unread while it is
  /// open stays unread until it is opened again.
  public func selectMessages(_ ids: Set<MessageID>) {
    guard let messageList else { return }
    if messageList.selectedIDs != ids { messageList.selectedIDs = ids }
    let open = ids.count == 1 ? ids.first : nil
    let opening = open != nil && open != reader.messageID
    reader.show(open)
    guard opening, let open, let message = messageList.message(open),
      MessageList.isUnread(message)
    else { return }
    // Counted from now: the action starts on the next turn of the main actor.
    actionsUnderWay += 1
    Task {
      await setRead(true, on: [open])
      actionsUnderWay -= 1
    }
  }

  /// Removes the temporary copies of opened attachments; the app calls it when it quits. While
  /// this model holds the store's lock (sync runs), every copy goes; otherwise another copy of
  /// the app may hold it and use the copies it opened, so only this model's own go. The first
  /// start of sync removes those an earlier run left.
  public func removeOpenedAttachmentCopies() {
    if syncState == .running {
      reader.removeTemporaryCopies()
    } else {
      reader.copies.removeOwn()
    }
  }

  /// A new, empty form to add an account with.
  public func makeAddAccountForm() -> AddAccountForm {
    AddAccountForm(model: self)
  }

  /// A form to enter a new password for `account`, when its password was rejected or is
  /// missing (``AccountSyncSummary/needsPassword``).
  public func makePasswordForm(for account: Account) -> PasswordForm {
    PasswordForm(account: account, model: self)
  }

  /// The engine on the opened store, opening it first when needed.
  func openedEngine() async throws -> MailEngine {
    if let engine { return engine }
    let task: Task<MailEngine, any Error>
    if let opening {
      task = opening
    } else {
      storeState = .opening
      let environment = environment
      task = Task {
        // `store.open`: until the engine is made, or the open fails.
        let tracer = environment.tracer
        let traced = tracer.begin(.storeOpen)
        defer { tracer.end(traced) }
        let database = try await environment.openDatabase()
        return MailEngine(
          database: database, credentialStore: environment.credentialStore,
          providerFactory: { [credentials = environment.credentialStore] account in
            environment.makeProvider(account, credentials)
          },
          clock: environment.clock, policy: environment.syncPolicy,
          reportBug: environment.reportBug, bodiesDirectory: environment.dataDirectory,
          tracer: tracer)
      }
      opening = task
    }
    do {
      let opened = try await task.value
      if engine == nil {
        engine = opened
        reader.engine = ReadingEngine(opened, additionalCharsets: environment.additionalCharsets)
        if actionEngine == nil { actionEngine = ActionEngine(opened) }
      }
      opening = nil
      return engine ?? opened
    } catch {
      opening = nil
      throw error
    }
  }

  /// Follows the engine's status from now on (once).
  private func observeStatus(of engine: MailEngine) {
    guard statusTask == nil else { return }
    let updates = engine.statusUpdates()
    statusTask = Task { [weak self] in
      for await status in updates {
        guard let self else { return }
        if syncStatus != status { syncStatus = status }
      }
    }
  }

  private func reloadAccounts() async throws {
    guard let engine else { return }
    // `accounts.read`, ended however this ends; its value is the number of accounts read.
    let tracer = environment.tracer
    let traced = tracer.begin(.accountsRead)
    var read = 0
    defer { tracer.end(traced, value: read) }
    let stored = try await engine.accounts()
    read = stored.count
    accounts = stored
    storeState = .open
    if stored.isEmpty { endLaunch(.noAccount) }
    observeMailboxes(of: stored, in: engine.database)
    observeUndoneActions(of: stored, in: engine)
    observeOutgoingMail(of: stored, in: engine)
  }

  /// Follows the report of undone actions of each of `accounts` not followed yet.
  private func observeUndoneActions(of accounts: [Account], in engine: MailEngine) {
    for account in accounts where undoneTasks[account.id] == nil {
      let id = account.id
      let values = engine.undoneActionUpdates(of: id)
      undoneTasks[id] = Task { [weak self] in
        do {
          for try await report in values {
            self?.received(report, of: id)
          }
        } catch is CancellationError {
        } catch {
          // Followed again by the next read of the accounts (``open()``, an added account).
          self?.undoneTasks[id] = nil
        }
      }
    }
  }

  private func received(_ report: [UndoneAction], of account: AccountID) {
    undoneByAccount[account] = report
    let all = Set(undoneByAccount.values.flatMap { $0 }.map(\.id))
    // An entry dismissed here stays hidden until the report no longer holds it.
    dismissedUndone.formIntersection(all)
    rebuildUndoneActions()
  }

  /// Rebuilds ``undoneActions`` from every account's report, without the entries dismissed.
  func rebuildUndoneActions() {
    let items = undoneByAccount.values.flatMap { $0 }
      .filter { !dismissedUndone.contains($0.id) }
      .sorted { $0.id < $1.id }
      .map(UndoneActionItem.init)
    if undoneActions != items { undoneActions = items }
  }

  /// Follows the mailboxes of each of `accounts` not followed yet.
  private func observeMailboxes(of accounts: [Account], in database: MailDatabase) {
    for account in accounts where mailboxTasks[account.id] == nil {
      let id = account.id
      let values = database.observeMailboxes(of: id)
      mailboxTasks[id] = Task { [weak self] in
        do {
          for try await summaries in values {
            self?.received(summaries, of: id)
          }
        } catch is CancellationError {
        } catch {
          self?.mailboxesFailed(of: id, error)
        }
      }
    }
  }

  private func received(_ summaries: [MailboxSummary], of account: AccountID) {
    let items = MailboxItem.items(summaries)
    if mailboxes[account] != items { mailboxes[account] = items }
    markSidebarShownOnce()
    selectFirstInboxOnce(of: account, in: items)
    // A selected mailbox that is gone (deleted on the server) is no longer selected. Any other
    // change (new mail, read state) leaves the selection and its list as they are.
    if let selected = selectedMailboxID, messageList?.mailbox.accountID == account,
      !items.contains(where: { $0.id == selected })
    {
      selectMailbox(nil)
    }
  }

  /// Marks `sidebar.shown` the first time every account has its mailboxes read (an account
  /// that has not synced yet has none, and counts once that is read), with the number of
  /// mailboxes as its value.
  private func markSidebarShownOnce() {
    guard !markedSidebarShown, !accounts.isEmpty,
      accounts.allSatisfy({ mailboxes[$0.id] != nil })
    else { return }
    markedSidebarShown = true
    environment.tracer.event(
      .sidebarShown, value: mailboxes.values.reduce(0) { $0 + $1.count })
    endLaunch(.sidebarShown)
  }

  /// Selects the first account's inbox the first time that account's mailboxes include one,
  /// when the environment asks for it (the measurement mode) and nothing is selected yet.
  private func selectFirstInboxOnce(of account: AccountID, in items: [MailboxItem]) {
    guard environment.selectsFirstInbox, !selectedFirstInbox, account == accounts.first?.id,
      let inbox = items.first(where: { $0.role == .inbox })
    else { return }
    selectedFirstInbox = true
    if selectedMailboxID == nil { selectMailbox(inbox.id) }
  }

  /// Reading an account's mailboxes failed: the store is shown as failed, and ``open()``
  /// follows them again.
  private func mailboxesFailed(of account: AccountID, _ error: any Error) {
    mailboxTasks[account] = nil
    storeState = .failed(AddAccountFailure(storing: error).message)
    endLaunch(.failed)
  }

  /// Stops following a removed account and lets go of what was shown of it, then reads the
  /// accounts again.
  func forgetAccount(_ id: AccountID) async {
    if messageList?.mailbox.accountID == id { selectMailbox(nil) }
    for tasks in [mailboxTasks, undoneTasks, draftTasks] { tasks[id]?.cancel() }
    mailboxTasks[id] = nil
    undoneTasks[id] = nil
    draftTasks[id] = nil
    outboxes[id]?.stop()
    outboxes[id] = nil
    mailboxes[id] = nil
    drafts[id] = nil
    undoneByAccount[id] = nil
    rebuildUndoneActions()
    for composer in composers.values where composer.accountID == id {
      composer.accountRemoved()
      composers[composer.id] = nil
    }
    do {
      try await Task { try await self.reloadAccounts() }.value
    } catch {
      storeState = .failed(AddAccountFailure(storing: error).message)
    }
  }

  /// Adds `account` with `secret` after checking that it signs in, as the command-line
  /// client's `account add` does: an account already added is refused before anything else;
  /// the secret is tried through a credential store of its own and stored (in the environment's
  /// credential store) only once the server accepted it, together with the account.
  ///
  /// The command-line client holds the data directory's lock from its duplicate check to its
  /// write; here, on the main actor, the sign-in is marked as being added before the stored
  /// accounts are read (before any suspension), and unmarked when the add ends however it
  /// ends. A second add of the same sign-in meanwhile is refused as being added; one that
  /// starts after the first ended reads the accounts after the first one's write.
  func add(_ account: Account, secret: AccountSecret, preset: ProviderPreset?)
    async throws(AddAccountFailure)
  {
    let signIn = SignIn(account)
    guard signInsBeingAdded.insert(signIn).inserted else {
      throw .beingAdded(email: account.emailAddress, server: account.incoming.host)
    }
    defer { signInsBeingAdded.remove(signIn) }
    let engine: MailEngine
    let existing: [Account]
    do {
      engine = try await openedEngine()
      existing = try await engine.accounts()
    } catch {
      throw AddAccountFailure(storing: error)
    }
    if existing.contains(where: { Self.signsInTheSame($0, account) }) {
      throw .alreadyAdded(email: account.emailAddress, server: account.incoming.host)
    }

    try await checkSignIn(account, secret: secret, preset: preset)

    do {
      try await engine.addAccount(account, secret: secret)
    } catch {
      throw AddAccountFailure(storing: error)
    }
    // The account is stored, so it is listed even when the add was cancelled meanwhile (the
    // sheet's Cancel): the list is read in a task of its own, which that cancel does not reach.
    do {
      try await Task { try await self.reloadAccounts() }.value
    } catch {
      storeState = .failed(AddAccountFailure(storing: error).message)
    }
  }

  /// Replaces the password of a stored account after checking that it signs in, as the
  /// command-line client's `account set-password` does: the secret is tried through a
  /// credential store of its own, and stored (in the environment's credential store) only once
  /// the server accepted it. The engine then forgets that the account waited for a password,
  /// and syncs it at once.
  func updatePassword(of id: AccountID, secret: AccountSecret) async throws(AddAccountFailure) {
    let engine: MailEngine
    let account: Account
    do {
      engine = try await openedEngine()
      guard let stored = try await engine.accounts().first(where: { $0.id == id }) else {
        throw MailStoreError.accountNotFound(id)
      }
      account = stored
    } catch {
      throw AddAccountFailure(storing: error)
    }
    try await checkSignIn(
      account, secret: secret, preset: ProviderPreset.of(account.providerKind))
    do {
      try await engine.updateAccount(account, secret: secret)
    } catch {
      throw AddAccountFailure(storing: error)
    }
  }

  /// Signs in once to `account`'s server with `secret`, held by a credential store of its own,
  /// so that nothing is stored when the server refuses it.
  private func checkSignIn(_ account: Account, secret: AccountSecret, preset: ProviderPreset?)
    async throws(AddAccountFailure)
  {
    let server = Self.serverName(account.incoming)
    let probe = InMemoryCredentialStore([account.id: secret])
    do {
      _ = try await MailEngine.checkSignIn(environment.makeProvider(account, probe))
    } catch let error as MailProviderError {
      throw AddAccountFailure(error, server: server, hint: preset?.signInHint)
    } catch is CancellationError {
      throw .cancelled
    } catch {
      throw .refused(server: server, detail: String(describing: error))
    }
  }

  /// Whether two accounts are the same sign-in: one address on one server as one user.
  static func signsInTheSame(_ one: Account, _ other: Account) -> Bool {
    SignIn(one) == SignIn(other)
  }

  /// What makes two accounts the same: the address and the server's name in any case, and the
  /// user name as it is (user names may be case sensitive).
  struct SignIn: Hashable {
    let emailAddress: String
    let host: String
    let username: String

    init(_ account: Account) {
      emailAddress = account.emailAddress.lowercased()
      host = account.incoming.host.lowercased()
      username = account.incoming.username
    }
  }

  /// "host:port".
  static func serverName(_ settings: ServerSettings) -> String {
    "\(settings.host):\(settings.port)"
  }

  /// How an account's incoming server is shown: "imap.example.com:993, TLS".
  public static func serverLabel(_ account: Account) -> String {
    let security =
      switch account.incoming.security {
      case .tls: "TLS"
      case .startTLS: "STARTTLS"
      case .none: "no encryption"
      }
    return "\(serverName(account.incoming)), \(security)"
  }

  /// The name of an account's provider: a preset's title, or "IMAP".
  public static func providerTitle(_ account: Account) -> String {
    ProviderPreset.of(account.providerKind)?.title ?? "IMAP"
  }
}
