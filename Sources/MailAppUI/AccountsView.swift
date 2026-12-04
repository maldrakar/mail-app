#if canImport(SwiftUI)
  import MailAppModel
  import MailModel
  import SwiftUI

  /// Every account, and the way to add one.
  struct AccountsView: View {
    let model: AppModel
    @State private var form: AddAccountForm?

    var body: some View {
      content
        .frame(minWidth: 480, minHeight: 320)
        .navigationTitle("Accounts")
        .toolbar {
          ToolbarItem {
            Button("Add Account", systemImage: "plus", action: addAccount)
              .disabled(model.storeState != .open)
          }
        }
        .sheet(item: $form) { form in
          AddAccountView(form: form)
        }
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
        List(model.accounts) { account in
          AccountRow(account: account)
        }
      }
    }

    private func addAccount() {
      form = model.makeAddAccountForm()
    }
  }

  /// One account: its name, address and server.
  private struct AccountRow: View {
    let account: Account

    var body: some View {
      VStack(alignment: .leading, spacing: 2) {
        Text(account.displayName).font(.headline)
        if account.displayName != account.emailAddress {
          Text(account.emailAddress)
        }
        Text("\(AppModel.providerTitle(account)) · \(AppModel.serverLabel(account))")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .padding(.vertical, 2)
    }
  }
#endif
