import MailAppUI
import SwiftUI

/// The app's entry point. Everything else lives in the package: the views in `MailAppUI`, the
/// state and logic of the screens in `MailAppModel` (0019).
@main
struct MailApp: App {
  /// Saves the open compose windows' text before the app quits.
  @NSApplicationDelegateAdaptor(MailAppDelegate.self) private var delegate

  var body: some Scene {
    MailAppScene()
  }
}
