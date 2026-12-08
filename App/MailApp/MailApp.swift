import MailAppUI
import SwiftUI

/// The app's entry point. Everything else lives in the package: the views in `MailAppUI`, the
/// state and logic of the screens in `MailAppModel` (0019).
@main
struct MailApp: App {
  /// Saves the open compose windows' text before the app quits.
  @NSApplicationDelegateAdaptor(MailAppDelegate.self) private var delegate

  var body: some Scene {
    // The hang watchdog runs in Debug builds only (and in measurement runs, whatever the
    // build): it wakes the process every 50 ms.
    #if DEBUG
      MailAppScene(watchesHangs: true)
    #else
      MailAppScene()
    #endif
  }
}
