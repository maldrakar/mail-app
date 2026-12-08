/// Every point the app marks, reviewed in this one file. Closed: a new point is a new case here
/// and a new name in `SignpostTracer`, which needs a static string for each.
///
/// The raw value is the point's name in a trace (Instruments, measurement output). The comment
/// of each case says where it begins and ends and what its value means; a point without a value
/// passes 0.
public enum TracePoint: String, CaseIterable, Hashable, Sendable {
  /// Whether a point is an interval (begun and ended) or a single moment (an event).
  public enum Kind: Hashable, Sendable {
    case interval
    case event
  }

  /// Interval: from the app's scene being made to ``sidebarShown``; with no account, to the store
  /// opening with none. End value: 0 sidebar shown, 1 no account, 2 the store or the mailboxes
  /// could not be read, 3 the app's model went away first.
  case launch = "launch"
  /// Event: the main window's task starts, before the app model opens.
  case launchWindow = "launch.window"
  /// Interval: opening the store, until the engine is made.
  case storeOpen = "store.open"
  /// Interval: reading the accounts. Value: the number of accounts.
  case accountsRead = "accounts.read"
  /// Event: the first time every account has mailboxes. Value: the number of mailboxes.
  case sidebarShown = "sidebar.shown"
  /// Interval: a page of the message list, from starting its query to its first result (a
  /// restarted query ends the old interval). Value: the page index.
  case listPage = "list.page"
  /// Interval: decoding a page's stored headers. Value: the number of rows.
  case listDecode = "list.decode"
  /// Interval: showing a page's new rows: comparing them with the rows shown, and replacing the
  /// changed ones in place when they are the same messages (otherwise a ``listRebuild`` follows
  /// it). Value: the page's rows at the begin; the rows replaced in place at the end.
  case listUpdate = "list.update"
  /// Interval: rebuilding the message list. Value: the number of messages.
  case listRebuild = "list.rebuild"
  /// Event: the first row of a message list appears, once per list shown (per mailbox selected).
  case listFirstRow = "list.first_row"
  /// Interval: compiling the web view's content rules. End value: 0 compiled, 1 failed.
  case rulesCompile = "rules.compile"
  /// Interval: from asking to read a message to its document loaded in the web view, or the read
  /// failing, showing no document (none to show, or the web view cannot show it), giving the
  /// document already shown, or being replaced. End value: 0 rendered, 1 failed or empty or not
  /// shown, 2 replaced, 3 already shown.
  case messageOpen = "message.open"
  /// Interval: loading a message to read, away from the main actor.
  case messageRead = "message.read"
  /// Interval: getting a message's body, from the store or the provider. Value: bytes.
  case bodyFetch = "body.fetch"
  /// Interval: parsing a message. Value: bytes.
  case messageParse = "message.parse"
  /// Interval: sanitising a message's HTML. Value: input bytes.
  case htmlSanitize = "html.sanitize"
  /// Interval: building the document the reading view shows. Value: document bytes.
  case documentBuild = "document.build"
  /// Interval: loading a document into the web view, until it has finished. Value: document
  /// bytes at the begin; at the end 0 finished, 1 failed, 2 the web view went away first.
  case webviewLoad = "webview.load"
  /// Interval: one sync pass of an account. Value: the number of mailboxes.
  case syncPass = "sync.pass"
  /// Interval: syncing one mailbox within a pass.
  case syncMailbox = "sync.mailbox"
  /// Event: the main thread answered, after a long wait (100 ms or more; 250 ms or more is a
  /// hang). Value: the full wait, in milliseconds.
  case hang = "hang"
  /// Event: the main thread has not answered for a long time (1 s) and still has not: a hang
  /// that is still going on. Its full length follows as a ``hang`` once it answers. Value: the
  /// wait so far, in milliseconds.
  case hangOngoing = "hang.ongoing"

  /// The point's name in a trace.
  public var name: String { rawValue }

  /// Whether the point is an interval or an event.
  public var kind: Kind {
    switch self {
    case .launchWindow, .sidebarShown, .listFirstRow, .hang, .hangOngoing:
      .event
    case .launch, .storeOpen, .accountsRead, .listPage, .listDecode, .listUpdate, .listRebuild,
      .rulesCompile, .messageOpen, .messageRead, .bodyFetch, .messageParse, .htmlSanitize,
      .documentBuild, .webviewLoad, .syncPass, .syncMailbox:
      .interval
    }
  }
}
