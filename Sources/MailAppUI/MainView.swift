#if canImport(SwiftUI)
  import MailAppModel
  import MailModel
  import SwiftUI

  /// The app's window: the accounts with their mailboxes in the sidebar, the selected
  /// mailbox's messages, and the selected message.
  struct MainView: View {
    let model: AppModel
    @State private var addAccountForm: AddAccountForm?
    @State private var passwordForm: PasswordForm?

    var body: some View {
      NavigationSplitView {
        SidebarView(
          model: model, addAccount: addAccount,
          enterPassword: { passwordForm = model.makePasswordForm(for: $0) }
        )
        .navigationSplitViewColumnWidth(min: 200, ideal: 250)
      } content: {
        content
          // The report of undone actions, whichever mailbox is selected (or none).
          .safeAreaInset(edge: .bottom, spacing: 0) { UndoneActionsBanner(model: model) }
          .navigationSplitViewColumnWidth(min: 280, ideal: 360)
      } detail: {
        ReadingView(reader: model.reader, model: model)
          .toolbar { MessageToolbar(model: model) }
      }
      .modifier(ActionPrompts(model: model))
      .focusedSceneValue(\.mailAppModel, model)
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
    }

    @ViewBuilder private var content: some View {
      if let list = model.messageList {
        MessageListView(model: model, list: list, title: selectedMailboxName)
          // A new list (another mailbox) starts at its top.
          .id(list.mailbox.id)
      } else {
        ContentUnavailableView(
          "No Mailbox Selected", systemImage: "tray",
          description: Text("Select a mailbox to see its messages."))
      }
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

  /// Every account with its sync status and its mailboxes, each under its own account.
  private struct SidebarView: View {
    let model: AppModel
    let addAccount: () -> Void
    let enterPassword: (Account) -> Void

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
          Text(message)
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
              }
            } header: {
              AccountHeader(
                account: account, summary: model.syncSummary(of: account.id),
                enterPassword: { enterPassword(account) })
            }
          }
        }
        .listStyle(.sidebar)
      }
    }

    private var selection: Binding<MailboxID?> {
      Binding(get: { model.selectedMailboxID }, set: { model.selectMailbox($0) })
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

  /// An account in the sidebar: its name, where its sync stands, and a way to enter a new
  /// password when the server rejected the stored one.
  private struct AccountHeader: View {
    let account: Account
    let summary: AccountSyncSummary
    let enterPassword: () -> Void

    var body: some View {
      VStack(alignment: .leading, spacing: 2) {
        Text(account.displayName)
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
    }

    private var help: String {
      var lines = [
        account.emailAddress,
        "\(AppModel.providerTitle(account)) · \(AppModel.serverLabel(account))",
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
