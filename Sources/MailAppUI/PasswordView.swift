#if canImport(SwiftUI)
  import MailAppModel
  import SwiftUI

  /// The sheet that replaces an account's password once the server rejected the stored one.
  struct PasswordView: View {
    @Bindable var form: PasswordForm
    @Environment(\.dismiss) private var dismiss
    @State private var submitting: Task<Void, Never>?

    var body: some View {
      VStack(spacing: 0) {
        Form {
          Section {
            LabeledContent("Account", value: form.account.emailAddress)
            SecureField(form.passwordTitle, text: $form.password)
          } header: {
            Text("Enter the Password Again")
          } footer: {
            Text(
              "The server did not accept the stored password. The new one is checked with the "
                + "server before it is stored."
            )
            .foregroundStyle(.secondary)
          }
          if case .failed(let failure) = form.state {
            Section {
              Text(failure.message).foregroundStyle(.red)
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
          Button("Save", action: submit)
            .keyboardShortcut(.defaultAction)
            .disabled(!form.canSubmit)
        }
        .padding()
      }
      .frame(width: 420)
      .onChange(of: form.state) {
        if form.state == .updated { dismiss() }
      }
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
