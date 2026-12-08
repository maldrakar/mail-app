// Apple-only (0019): without WebKit (Linux) this file is empty.
#if canImport(WebKit) && canImport(AppKit)
  import AppKit
  import Foundation
  import MailAppModel
  import MailContent
  import MailTrace
  import WebKit

  /// The web view that shows a message's document (0009): JavaScript off, a non-persistent
  /// website data store, a content rule list that blocks every load with an address but inline
  /// (`cid:`) images (and, for a message whose remote images are allowed, `http` and `https`
  /// images), every navigation cancelled and links handed to the user's browser.
  ///
  /// WebKit does not apply content rules to `data:` addresses: a `data:` load of any type (an
  /// image, a style sheet, a font, a frame) passes them. What keeps those out is the document:
  /// the sanitiser keeps `data:` only in image sources, and the document's content security
  /// policy (``MailAppModel/ReadingDocument/contentSecurityPolicy``) allows `data:` for images
  /// only. A `data:` load never reaches a host either way.
  ///
  /// Nothing in it may reach a host by itself: Safe Browsing lookups and link previews (which
  /// load the linked page) are off, the context menu keeps only items that stay on this Mac, and
  /// the documents it shows set no base address, which also keeps WebKit's DNS prefetching off
  /// (it runs for `http` and `https` documents only; the document also turns it off itself).
  enum MailWebView {
    /// The scheme of inline parts (RFC 2392), served from the message by ``InlinePartHandler``.
    static let inlinePartScheme = "cid"

    /// A configuration for showing one message, with or without its remote images, before the
    /// rule list is added (``configure(_:ruleList:)``).
    @MainActor static func configuration(inlineParts: InlinePartHandler) -> WKWebViewConfiguration {
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = .nonPersistent()
      let page = WKWebpagePreferences()
      page.allowsContentJavaScript = false
      // Turns off further web features an attacker could use (just-in-time compilation, web
      // fonts, WebGL and the like); mail needs none of them.
      page.isLockdownModeEnabled = true
      configuration.defaultWebpagePreferences = page
      configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
      configuration.preferences.isFraudulentWebsiteWarningEnabled = false
      configuration.preferences.isElementFullscreenEnabled = false
      configuration.mediaTypesRequiringUserActionForPlayback = .all
      configuration.allowsAirPlayForMediaPlayback = false
      configuration.setURLSchemeHandler(inlineParts, forURLScheme: inlinePartScheme)
      return configuration
    }

    /// A web view on `configuration` whose content rules are `ruleList`, with the settings that
    /// keep it from loading anything by itself.
    @MainActor static func makeWebView(
      configuration: WKWebViewConfiguration, ruleList: WKContentRuleList
    ) -> MessageWKWebView {
      configuration.userContentController.removeAllContentRuleLists()
      configuration.userContentController.add(ruleList)
      let webView = MessageWKWebView(frame: .zero, configuration: configuration)
      webView.allowsLinkPreview = false
      webView.allowsBackForwardNavigationGestures = false
      webView.allowsMagnification = true
      return webView
    }

    // MARK: Content rules

    /// The identifiers under which the two rule lists are compiled.
    static let blockingIdentifier = "mail-app.remote-loads-blocked.v1"
    static let allowingImagesIdentifier = "mail-app.remote-images-allowed.v1"

    /// The content rule list for a message: every load blocked, then inline (`cid:`) images
    /// allowed again, and with `remoteImages`, `http` and `https` images too. The `data:` rule
    /// states the intent only: WebKit does not apply content rules to `data:` addresses at all
    /// (the document's own policy limits those to images; see ``MailWebView``).
    ///
    /// WebKit's rules tell loads apart by address, resource type and the page's address only:
    /// nothing says what asked for an image (an `img` element, or a style sheet's rule for
    /// `:hover`, an opened `details` element or a window size), so allowing remote images
    /// allows them all.
    static func ruleListJSON(remoteImages: Bool) -> String {
      let blockAll = #"{"trigger":{"url-filter":".*"},"action":{"type":"block"}}"#
      let images = #""resource-type":["image"]"#
      var rules = [blockAll]
      if remoteImages {
        rules.append(
          #"{"trigger":{"url-filter":"^https?://","# + images
            + #"},"action":{"type":"ignore-previous-rules"}}"#)
      }
      rules.append(
        #"{"trigger":{"url-filter":"^cid:","# + images
          + #"},"action":{"type":"ignore-previous-rules"}}"#)
      rules.append(
        #"{"trigger":{"url-filter":"^data:","# + images
          + #"},"action":{"type":"ignore-previous-rules"}}"#)
      return "[" + rules.joined(separator: ",") + "]"
    }

    /// Compiles both rule lists in `store` (by default the app's, in its container).
    @MainActor static func compileRuleLists(in store: WKContentRuleListStore = .default())
      async throws -> RuleLists
    {
      let blocking = try await store.compileContentRuleList(
        forIdentifier: blockingIdentifier, encodedContentRuleList: ruleListJSON(remoteImages: false)
      )
      let allowing = try await store.compileContentRuleList(
        forIdentifier: allowingImagesIdentifier,
        encodedContentRuleList: ruleListJSON(remoteImages: true))
      guard let blocking, let allowing else { throw RuleListError() }
      return RuleLists(blocking: blocking, allowingImages: allowing)
    }

    /// The compiled rule lists.
    struct RuleLists {
      let blocking: WKContentRuleList
      let allowingImages: WKContentRuleList

      func list(remoteImages: Bool) -> WKContentRuleList {
        remoteImages ? allowingImages : blocking
      }
    }

    struct RuleListError: Error, CustomStringConvertible {
      var description: String { "the web view's content rules could not be compiled" }
    }

    // MARK: Navigation

    /// What happens to a navigation in the web view.
    enum NavigationDecision: Equatable {
      /// It goes ahead: only the app's own load of the message's document.
      case allow
      /// It is cancelled.
      case cancel
      /// It is cancelled, and the address is opened outside the app (the user's browser or
      /// mail app).
      case openExternally(URL)
    }

    /// The schemes of links that are opened outside the app when clicked (the sanitiser keeps
    /// no others, 0021).
    static let externalSchemes: Set<String> = ["http", "https", "mailto"]

    /// Decides a navigation: the document the app loads (`about:blank`, as it sets no base
    /// address) goes ahead in the main frame; a clicked link to `http`, `https` or `mailto` is
    /// cancelled and opened outside; everything else (other schemes, frames, redirects, form
    /// submissions, reloads) is cancelled.
    static func decide(url: URL?, type: WKNavigationType, targetsMainFrame: Bool)
      -> NavigationDecision
    {
      guard let url else { return .cancel }
      let scheme = url.scheme?.lowercased() ?? ""
      if type == .linkActivated {
        return externalSchemes.contains(scheme) ? .openExternally(url) : .cancel
      }
      if type == .other, targetsMainFrame, url.absoluteString == "about:blank" { return .allow }
      return .cancel
    }

    // MARK: Context menu

    /// The context menu items kept: they copy what is selected, or speak it with the system's
    /// voices on this Mac. The others are removed: opening or downloading a link or an image,
    /// reloading or opening in a new window load something; Look Up and Translate may send the
    /// selection to online services; Share hands it to share extensions, which may send it
    /// anywhere.
    static let keptMenuItems: Set<String> = [
      "WKMenuItemIdentifierCopy", "WKMenuItemIdentifierCopyLink", "WKMenuItemIdentifierCopyImage",
      "WKMenuItemIdentifierSpeechMenu",
    ]
  }

  /// The message's web view: its context menu keeps only the items of
  /// ``MailWebView/keptMenuItems``.
  final class MessageWKWebView: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
      super.willOpenMenu(menu, with: event)
      for item in menu.items.reversed() where !item.isSeparatorItem {
        if !MailWebView.keptMenuItems.contains(item.identifier?.rawValue ?? "") {
          menu.removeItem(item)
        }
      }
      while menu.items.first?.isSeparatorItem == true { menu.removeItem(at: 0) }
      while menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.items.count - 1) }
    }
  }

  /// The navigation delegate of the message's web view: applies
  /// ``MailWebView/decide(url:type:targetsMainFrame:)`` and hands links to `openExternally`;
  /// ends the document's load (``documentLoad``) when the web view has finished it or failed.
  @MainActor
  final class MessageNavigationDelegate: NSObject, WKNavigationDelegate {
    /// The load of the message's document: its navigation, its `webview.load` interval, and
    /// what to call when it ends.
    struct DocumentLoad {
      /// The navigation `loadHTMLString` returned; `nil` matches any navigation.
      let navigation: WKNavigation?
      let interval: TraceInterval
      let tracer: any Tracer
      /// Called once, with whether the document was shown.
      let loaded: @MainActor (Bool) -> Void
    }

    let openExternally: @MainActor (URL) -> Void
    /// The document's load under way, until it finishes, fails or is abandoned.
    var documentLoad: DocumentLoad?

    init(openExternally: @escaping @MainActor (URL) -> Void) {
      self.openExternally = openExternally
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      endDocumentLoad(navigation, shown: true)
    }

    func webView(
      _ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error
    ) {
      endDocumentLoad(navigation, shown: false)
    }

    func webView(
      _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: any Error
    ) {
      endDocumentLoad(navigation, shown: false)
    }

    /// Ends the document's load, if `navigation` is its own: `webview.load` with 0 (shown) or
    /// 1 (failed), then its `loaded`. Once only: later navigations end nothing.
    private func endDocumentLoad(_ navigation: WKNavigation?, shown: Bool) {
      guard let load = documentLoad, load.navigation == nil || load.navigation === navigation
      else { return }
      documentLoad = nil
      load.tracer.end(load.interval, value: shown ? 0 : 1)
      load.loaded(shown)
    }

    /// Ends the document's load, if it is still under way, as abandoned (`webview.load` with 2):
    /// the web view goes away. Calls nothing.
    func abandonDocumentLoad() {
      guard let load = documentLoad else { return }
      documentLoad = nil
      load.tracer.end(load.interval, value: 2)
    }

    func webView(
      _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
      let decision = MailWebView.decide(
        url: navigationAction.request.url, type: navigationAction.navigationType,
        targetsMainFrame: navigationAction.targetFrame?.isMainFrame ?? false)
      switch decision {
      case .allow:
        decisionHandler(.allow)
      case .cancel:
        decisionHandler(.cancel)
      case .openExternally(let url):
        decisionHandler(.cancel)
        openExternally(url)
      }
    }

    func webView(
      _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
      decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
      // Only the app's own document is shown; a response that would start a download is not.
      decisionHandler(navigationResponse.canShowMIMEType ? .allow : .cancel)
    }
  }

  /// Serves a message's inline parts to its web view under `cid:` addresses (RFC 2392): image
  /// parts only, decoded away from the main actor.
  @MainActor
  final class InlinePartHandler: NSObject, WKURLSchemeHandler {
    /// The message whose parts are served.
    var message: ReadingMessage?
    private var running: [ObjectIdentifier: any WKURLSchemeTask] = [:]

    /// The `cid:` address `url` is, as written, or `nil` for another scheme or no Content-ID.
    /// The lookup (``ReadableMessage/part(contentID:)``) takes the scheme off and
    /// percent-decodes, once, as it does for the sanitised HTML's addresses when it tells the
    /// inline images from the attachments: so `cid:cid:x` names the Content-ID `cid:x` in both.
    nonisolated static func address(of url: URL) -> String? {
      let text = url.absoluteString
      guard let colon = text.firstIndex(of: ":"),
        text[..<colon].lowercased() == MailWebView.inlinePartScheme,
        text.index(after: colon) < text.endIndex
      else { return nil }
      return text
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
      guard let url = urlSchemeTask.request.url, let address = Self.address(of: url),
        let part = message?.inlinePart(contentID: address), part.mediaType.hasPrefix("image/")
      else {
        urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
        return
      }
      let key = ObjectIdentifier(urlSchemeTask)
      running[key] = urlSchemeTask
      let mediaType = part.mediaType
      Task {
        let data = await Self.decode(part)
        // A task the web view stopped meanwhile must not be called any more.
        guard let task = running.removeValue(forKey: key) else { return }
        task.didReceive(
          URLResponse(
            url: url, mimeType: mediaType, expectedContentLength: data.count,
            textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
      }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
      running[ObjectIdentifier(urlSchemeTask)] = nil
    }

    @concurrent private static func decode(_ part: MessagePart) async -> Data {
      Data(part.decodedData())
    }
  }
#endif
