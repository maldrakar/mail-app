import MailAppUI
import SwiftUI

/// The app's entry point. Everything else lives in the package: the views in `MailAppUI`, the
/// state and logic of the screens in `MailAppModel` (0019).
@main
struct MailApp: App {
  var body: some Scene {
    MailAppScene()
  }
}
