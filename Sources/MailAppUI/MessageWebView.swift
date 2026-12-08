#if canImport(SwiftUI) && canImport(WebKit) && canImport(AppKit)
  import AppKit
  import MailAppModel
  import MailTrace
  import SwiftUI
  import WebKit

  /// A message's document in the web view of ``MailWebView``. The view is made for one message
  /// and one remote-image choice (the caller gives it an identity of both), so its rule list
  /// is fixed before anything loads, and the document is loaded once.
  ///
  /// The load is marked as `webview.load` on `tracer`, from just before the document is handed
  /// to the web view until the web view has finished it (or failed, or gone away first); then
  /// `loaded` says whether it was shown.
  struct MessageWebView: NSViewRepresentable {
    let message: ReadingMessage
    let document: String
    let ruleLists: MailWebView.RuleLists
    let tracer: any Tracer
    let openExternally: @MainActor (URL) -> Void
    /// Called once the web view has finished loading the document (`true`) or failed (`false`).
    let loaded: @MainActor (Bool) -> Void

    @MainActor final class Coordinator {
      let inlineParts = InlinePartHandler()
      let navigation: MessageNavigationDelegate

      init(openExternally: @escaping @MainActor (URL) -> Void) {
        navigation = MessageNavigationDelegate(openExternally: openExternally)
      }
    }

    func makeCoordinator() -> Coordinator {
      Coordinator(openExternally: openExternally)
    }

    func makeNSView(context: Context) -> MessageWKWebView {
      let coordinator = context.coordinator
      coordinator.inlineParts.message = message
      let webView = MailWebView.makeWebView(
        configuration: MailWebView.configuration(inlineParts: coordinator.inlineParts),
        ruleList: ruleLists.list(remoteImages: message.remoteImagesLoaded))
      webView.navigationDelegate = coordinator.navigation
      webView.setAccessibilityLabel("Message")
      let interval = tracer.begin(.webviewLoad, value: document.utf8.count)
      let navigation = webView.loadHTMLString(document, baseURL: nil)
      coordinator.navigation.documentLoad = MessageNavigationDelegate.DocumentLoad(
        navigation: navigation, interval: interval, tracer: tracer, loaded: loaded)
      return webView
    }

    func updateNSView(_ webView: MessageWKWebView, context: Context) {
      // The same message read again with the same images: the same document, already shown.
      context.coordinator.inlineParts.message = message
    }

    static func dismantleNSView(_ webView: MessageWKWebView, coordinator: Coordinator) {
      webView.stopLoading()
      webView.navigationDelegate = nil
      coordinator.navigation.abandonDocumentLoad()
    }
  }
#endif
