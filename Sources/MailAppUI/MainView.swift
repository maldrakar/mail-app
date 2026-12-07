#if canImport(SwiftUI)
  import MailAppModel
  import MailModel
  import SwiftUI

  /// The app's window: the accounts with their mailboxes, drafts and outbox in the sidebar,
  /// the selected mailbox's messages (or the drafts or the outbox), and the selected message.
  struct MainView: View {
    let model: AppModel
    @State private var addAccountForm: AddAccountForm?
    @State private var passwordForm: PasswordForm?
    @State private var settingsAccount: Account?
    /// The account's drafts or outbox, when one of them is selected instead of a mailbox.
    @State private var outgoingSelection: SidebarItem?

    var body: some View {
      NavigationSplitView {
        SidebarView(
          model: model, outgoingSelection: $outgoingSelection, addAccount: addAccount,
          enterPassword: { passwordForm = model.makePasswordForm(for: $0) },
          showSettings: { settingsAccount = $0 }
        )
        .navigationSplitViewColumnWidth(min: 200, ideal: 250)
      } content: {
        content
          // The report of undone actions, whichever mailbox is selected (or none).
          .safeAreaInset(edge: .bottom, spacing: 0) { UndoneActionsBanner(model: model) }
          .navigationSplitViewColumnWidth(min: 280, ideal: 360)
      } detail: {
        detail
          .toolbar { MessageToolbar(model: model) }
      }
      .modifier(ActionPrompts(model: model))
      .modifier(OutgoingPrompts(model: model))
      .focusedSceneValue(\.mailAppModel, model)
      // Published with the model: a sheet's window belongs to this scene, so the model may
      // still be the focused one while a sheet's text field has the keys.
      .focusedSceneValue(\.mainWindowHasSheet, hasSheet)
      .toolbar {
        ToolbarItem {
          Button("Add Account", systemImage: "plus", action: addAccount)
            .disabled(model.storeState != .open)
        }
      }
      .sheet(item: $addAccountForm) { form in
        AddAccountView(form: form)
      }
      .sheet(item: $passwordForm) { form in
        PasswordView(form: form)
      }
      .sheet(item: $settingsAccount) { account in
        AccountSettingsView(model: model, account: account)
      }
      // Here, not in the reading view: it stays up whatever is selected meanwhile, and the
      // Message menu counts it (AppModel.presentsOverMainWindow).
      .alert(
        "Attachment", isPresented: attachmentFailureShown,
        presenting: model.reader.attachmentFailure
      ) { _ in
        Button("OK") { model.reader.dismissAttachmentFailure() }
      } message: { failure in
        Text(failure.message)
      }
    }

    private var attachmentFailureShown: Binding<Bool> {
      Binding(
        get: { model.reader.attachmentFailure != nil },
        set: { if !$0 { model.reader.dismissAttachmentFailure() } })
    }

    @ViewBuilder private var content: some View {
      if case .drafts(let account) = outgoingSelection, hasAccount(account) {
        DraftsListView(model: model, account: account)
      } else if case .outbox(let account) = outgoingSelection, hasAccount(account),
        let outbox = model.outboxes[account]
      {
        OutboxView(model: model, outbox: outbox)
      } else if let list = model.messageList {
        MessageListView(model: model, list: list, title: selectedMailboxName)
          // A new list (another mailbox) starts at its top.
          .id(list.mailbox.id)
      } else {
        ContentUnavailableView(
          "No Mailbox Selected", systemImage: "tray",
          description: Text("Select a mailbox to see its messages."))
      }
    }

    @ViewBuilder private var detail: some View {
      switch outgoingSelection {
      case .drafts:
        ContentUnavailableView(
          "Drafts Open in Their Own Windows", systemImage: "square.and.pencil",
          description: Text("Double-click a draft to go on writing it."))
      case .outbox:
        ContentUnavailableView(
          "Outbox", systemImage: "tray.and.arrow.up",
          description: Text("Messages wait here until their account’s server takes them."))
      case .mailbox, nil:
        ReadingView(reader: model.reader, model: model)
      }
    }

    /// Whether a sheet, dialog or alert is up over this window: its own sheets, or the model's
    /// questions and failures.
    private var hasSheet: Bool {
      addAccountForm != nil || passwordForm != nil || settingsAccount != nil
        || model.presentsOverMainWindow
    }

    private func hasAccount(_ id: AccountID) -> Bool {
      model.accounts.contains { $0.id == id }
    }

    private var selectedMailboxName: String {
      guard let id = model.selectedMailboxID else { return "" }
      for items in model.mailboxes.values {
        if let item = items.first(where: { $0.id == id }) { return item.name }
      }
      return ""
    }

    private func addAccount() {
      addAccountForm = model.makeAddAccountForm()
    }
  }

  /// What the sidebar can select: a mailbox, or an account's drafts or outbox.
  enum SidebarItem: Hashable {
    case mailbox(MailboxID)
    case drafts(AccountID)
    case outbox(AccountID)
  }

  /// Every account with its sync status, its mailboxes, its drafts and its outbox, each under
  /// its own account.
  private struct SidebarView: View {
    let model: AppModel
    @Binding var outgoingSelection: SidebarItem?
    let addAccount: () -> Void
    let enterPassword: (Account) -> Void
    let showSettings: (Account) -> Void

    var body: some View {
      content
        .safeAreaInset(edge: .bottom) { syncProblem }
    }

    @ViewBuilder private var content: some View {
      switch model.storeState {
      case .closed, .opening:
        ProgressView("Opening the mail store")
      case .failed(let message):
        ContentUnavailableView {
          Label("The Mail Store Could Not Be Opened", systemImage: "exclamationmark.triangle")
        } description: {
          // Why File > New Message is disabled meanwhile.
          Text(
            [message, model.newMessageUnavailableReason].compactMap(\.self)
              .joined(separator: "\n\n"))
        } actions: {
          Button("Try Again") { Task { await model.open() } }
        }
      case .open where model.accounts.isEmpty:
        ContentUnavailableView {
          Label("No Accounts", systemImage: "tray")
        } description: {
          Text("Add an account with its password, or an app password where the provider needs one.")
        } actions: {
          Button("Add Account", action: addAccount)
        }
      case .open:
        List(selection: selection) {
          ForEach(model.accounts) { account in
            Section {
              ForEach(model.mailboxes[account.id] ?? []) { item in
                MailboxRow(item: item)
                  .tag(SidebarItem.mailbox(item.id))
              }
              Label("Drafts", systemImage: "doc.text")
                .badge(model.drafts[account.id]?.count ?? 0)
                .tag(SidebarItem.drafts(account.id))
              Label("Outbox", systemImage: "tray.and.arrow.up")
                .badge(model.outboxes[account.id]?.unsentCount ?? 0)
                .tag(SidebarItem.outbox(account.id))
            } header: {
              AccountHeader(
                account: account, summary: model.syncSummary(of: account.id),
                enterPassword: { enterPassword(account) },
                showSettings: { showSettings(account) })
            }
          }
        }
        .listStyle(.sidebar)
      }
    }

    private var selection: Binding<SidebarItem?> {
      Binding(
        get: { outgoingSelection ?? model.selectedMailboxID.map(SidebarItem.mailbox) },
        set: { item in
          switch item {
          case .mailbox(let id):
            outgoingSelection = nil
            model.selectMailbox(id)
          case .drafts, .outbox:
            outgoingSelection = item
            model.selectMailbox(nil)
          case nil:
            outgoingSelection = nil
            model.selectMailbox(nil)
          }
        })
    }

    /// Why this app does not sync, when it does not.
    @ViewBuilder private var syncProblem: some View {
      switch model.syncState {
      case .busy(let message), .failed(let message):
        VStack(alignment: .leading, spacing: 6) {
          Label("Not Syncing", systemImage: "exclamationmark.arrow.trianglehead.2.clockwise")
            .font(.headline)
          Text(message)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Button("Try Again") { Task { await model.startSync() } }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
      case .notStarted, .starting, .running:
        EmptyView()
      }
    }
  }

  /// An account in the sidebar: its name, where its sync stands, a way to enter a new
  /// password when the server rejected the stored one, and its settings.
  private struct AccountHeader: View {
    let account: Account
    let summary: AccountSyncSummary
    let enterPassword: () -> Void
    let showSettings: () -> Void

    var body: some View {
      VStack(alignment: .leading, spacing: 2) {
        HStack {
          Text(account.displayName)
          Spacer()
          Button(
            "Settings for \(account.displayName)", systemImage: "gearshape", action: showSettings
          )
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .help("Account settings: outgoing server, Sent mail, removing the account")
        }
        HStack(spacing: 4) {
          if summary.state == .needsAttention {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.yellow)
              .accessibilityHidden(true)
          }
          Text(summary.text)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        if let pending = summary.pendingChanges {
          Label(pending, systemImage: "arrow.up.circle")
            .font(.caption)
            .foregroundStyle(summary.pendingIssue == nil ? Color.secondary : Color.orange)
        }
        if summary.needsPassword {
          Button("Enter Password…", action: enterPassword)
            .controlSize(.small)
        }
      }
      .help(help)
      .contextMenu {
        Button("Account Settings…", action: showSettings)
      }
    }

    private var help: String {
      var lines = [
        account.emailAddress,
        "\(AppModel.providerTitle(account)) · \(AppModel.serverLabel(account))",
        "Sending: \(AppModel.outgoingServerLabel(account))",
      ]
      if let issue = summary.issue { lines.append(issue) }
      if let issue = summary.pendingIssue { lines.append("Sending your changes: \(issue)") }
      return lines.joined(separator: "\n")
    }
  }

  /// A mailbox in the sidebar, with its number of unread messages.
  private struct MailboxRow: View {
    let item: MailboxItem

    var body: some View {
      Label(item.name, systemImage: symbol)
        .badge(item.unreadCount)
        .padding(.leading, CGFloat(item.depth) * 12)
    }

    private var symbol: String {
      switch item.role {
      case .inbox: "tray"
      case .sent: "paperplane"
      case .drafts: "doc"
      case .trash: "trash"
      case .junk: "xmark.bin"
      case .archive: "archivebox"
      case .allMail: "tray.2"
      case .flagged: "flag"
      case .none: "folder"
      }
    }
  }
#endif
