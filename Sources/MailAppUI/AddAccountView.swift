#if canImport(SwiftUI)
  import MailAppModel
  import MailEngine
  import SwiftUI

  /// The sheet that adds an account: address, provider (or server), password.
  struct AddAccountView: View {
    @Bindable var form: AddAccountForm
    @Environment(\.dismiss) private var dismiss
    @State private var submitting: Task<Void, Never>?

    var body: some View {
      VStack(spacing: 0) {
        Form {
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
          if !messages.isEmpty {
            Section {
              ForEach(messages, id: \.self) { message in
                Text(message).foregroundStyle(.red)
              }
            }
          }
        }
        .formStyle(.grouped)
        .disabled(form.state == .checking)

        HStack {
          if form.state == .checking {
            ProgressView().controlSize(.small)
            Text("Signing in…").foregroundStyle(.secondary)
          }
          Spacer()
          Button("Cancel", action: cancel)
            .keyboardShortcut(.cancelAction)
          Button("Add", action: submit)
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

    private var automaticTitle: String {
      form.presetFromAddress.map { "Automatic (\($0.title))" } ?? "Automatic"
    }

    private var messages: [String] {
      var messages = form.visibleProblems.map(\.message)
      if case .failed(let failure) = form.state { messages.append(failure.message) }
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
