#if canImport(SwiftUI)
  import MailAppModel
  import MailEngine
  import SwiftUI

  /// The sheet that adds an account: address, provider (or server), password, and the outgoing
  /// server when no preset gives one (or the user sets it by hand).
  struct AddAccountView: View {
    @Bindable var form: AddAccountForm
    @Environment(\.dismiss) private var dismiss
    @State private var submitting: Task<Void, Never>?

    var body: some View {
      VStack(spacing: 0) {
        Form {
          incoming
            // Once the account is added, only its outgoing server can still change here.
            .disabled(form.addedWithoutOutgoingServer != nil)
          outgoing
          if !messages.isEmpty {
            Section {
              ForEach(messages, id: \.self) { message in
                Text(message).foregroundStyle(.red)
              }
            }
          }
        }
        .formStyle(.grouped)
        .disabled(form.isBusy)

        HStack {
          if let progress {
            ProgressView().controlSize(.small)
            Text(progress).foregroundStyle(.secondary)
          }
          Spacer()
          Button(form.addedWithoutOutgoingServer == nil ? "Cancel" : "Set Up Later", action: cancel)
            .keyboardShortcut(.cancelAction)
          Button(form.addedWithoutOutgoingServer == nil ? "Add" : "Check Again", action: submit)
            .keyboardShortcut(.defaultAction)
            .disabled(!form.canSubmit)
        }
        .padding()
      }
      .frame(width: 460)
      .onChange(of: form.state) {
        if case .added = form.state { dismiss() }
      }
    }

    @ViewBuilder private var incoming: some View {
      Section {
        TextField("Email address", text: $form.emailAddress)
        TextField("Name", text: $form.displayName, prompt: Text("Same as the address"))
        Picker("Provider", selection: $form.server) {
          Text(automaticTitle).tag(AddAccountForm.ServerChoice.automatic)
          ForEach(AddAccountForm.presets, id: \.name) { preset in
            Text(preset.title).tag(AddAccountForm.ServerChoice.preset(preset))
          }
          Text("Other IMAP server").tag(AddAccountForm.ServerChoice.other)
        }
      }
      if form.needsServerDetails {
        Section("IMAP Server") {
          TextField("Server", text: $form.host, prompt: Text("imap.example.com"))
          TextField("Port", value: $form.port, format: .number.grouping(.never))
          Toggle("Use TLS", isOn: $form.usesTLS)
        }
      }
      Section {
        TextField("User name", text: $form.username, prompt: Text("Same as the address"))
        SecureField(form.passwordTitle, text: $form.password)
      } footer: {
        if let preset = form.preset, preset.usesAppPassword {
          Text("\(preset.title) needs an app password, not the account's password.")
            .foregroundStyle(.secondary)
        }
      }
    }

    @ViewBuilder private var outgoing: some View {
      if let preset = form.preset, !preset.outgoingHost.isEmpty {
        Section {
          Toggle("Set the outgoing server by hand", isOn: $form.setsOutgoingServer)
            .disabled(form.addedWithoutOutgoingServer != nil)
        } footer: {
          if !form.setsOutgoingServer {
            Text("Mail is sent through \(preset.outgoingHost).").foregroundStyle(.secondary)
          }
        }
      }
      if form.asksForOutgoingServer {
        Section {
          OutgoingFieldsView(fields: $form.outgoing, asksForPassword: true)
        } header: {
          Text("Outgoing Server (SMTP)")
        } footer: {
          if form.preset == nil {
            Text(
              "Leave the server empty to set it later in the account’s settings; until then, "
                + "nothing can be sent from the account."
            )
            .foregroundStyle(.secondary)
          }
        }
      }
    }

    private var progress: String? {
      switch form.state {
      case .checking: "Signing in…"
      case .checkingOutgoing: "Checking the outgoing server…"
      default: nil
      }
    }

    private var automaticTitle: String {
      form.presetFromAddress.map { "Automatic (\($0.title))" } ?? "Automatic"
    }

    private var messages: [String] {
      var messages = form.visibleProblems.map(\.message)
      switch form.state {
      case .failed(let failure):
        messages.append(failure.message)
      case .outgoingFailed(_, let failure):
        messages.append(
          "The account was added, but its outgoing server was not saved: \(failure.message) "
            + "Correct it and choose Check Again, or set it up later in the account’s settings.")
      default:
        break
      }
      return messages
    }

    private func submit() {
      submitting = Task { await form.submit() }
    }

    private func cancel() {
      submitting?.cancel()
      dismiss()
    }
  }
#endif
