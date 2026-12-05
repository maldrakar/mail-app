// Apple-only (0019): without WebKit (Linux) this target is empty.
#if canImport(WebKit) && canImport(AppKit)
  import AppKit
  import Foundation
  import Testing
  import WebKit

  @testable import MailAppUI

  /// The message web view's configuration (0009), without loading a page: JavaScript off, a
  /// non-persistent data store, the exact content rules, and the navigation policy.
  @MainActor
  @Suite(.timeLimit(.minutes(1)))
  struct MailWebViewTests {
    @Test func theConfigurationTurnsOffScriptsStorageAndLookups() throws {
      let handler = InlinePartHandler()
      let configuration = MailWebView.configuration(inlineParts: handler)
      #expect(configuration.defaultWebpagePreferences.allowsContentJavaScript == false)
      #expect(configuration.defaultWebpagePreferences.isLockdownModeEnabled)
      #expect(configuration.websiteDataStore.isPersistent == false)
      #expect(configuration.preferences.javaScriptCanOpenWindowsAutomatically == false)
      #expect(configuration.preferences.isFraudulentWebsiteWarningEnabled == false)
      #expect(configuration.preferences.isElementFullscreenEnabled == false)
      #expect(configuration.urlSchemeHandler(forURLScheme: "cid") === handler)
      #expect(configuration.mediaTypesRequiringUserActionForPlayback == .all)
    }

    @Test func theRuleListsAreExactlyTheseAndCompile() async throws {
      #expect(
        MailWebView.ruleListJSON(remoteImages: false)
          == #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},"#
          + #"{"trigger":{"url-filter":"^cid:","resource-type":["image"]},"#
          + #""action":{"type":"ignore-previous-rules"}},"#
          + #"{"trigger":{"url-filter":"^data:","resource-type":["image"]},"#
          + #""action":{"type":"ignore-previous-rules"}}]"#)
      #expect(
        MailWebView.ruleListJSON(remoteImages: true)
          == #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},"#
          + #"{"trigger":{"url-filter":"^https?://","resource-type":["image"]},"#
          + #""action":{"type":"ignore-previous-rules"}},"#
          + #"{"trigger":{"url-filter":"^cid:","resource-type":["image"]},"#
          + #""action":{"type":"ignore-previous-rules"}},"#
          + #"{"trigger":{"url-filter":"^data:","resource-type":["image"]},"#
          + #""action":{"type":"ignore-previous-rules"}}]"#)
      // Valid JSON, as WebKit reads it.
      for remoteImages in [false, true] {
        let json = MailWebView.ruleListJSON(remoteImages: remoteImages)
        #expect(try JSONSerialization.jsonObject(with: Data(json.utf8)) is [[String: Any]])
      }

      // And WebKit compiles them (in a store of the test's own, removed afterwards).
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
        "MailWebViewTests-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: folder) }
      let store = try #require(WKContentRuleListStore(url: folder))
      let lists = try await MailWebView.compileRuleLists(in: store)
      #expect(lists.list(remoteImages: false) === lists.blocking)
      #expect(lists.list(remoteImages: true) === lists.allowingImages)
      #expect(lists.blocking.identifier == MailWebView.blockingIdentifier)
      #expect(lists.allowingImages.identifier == MailWebView.allowingImagesIdentifier)
    }

    @Test func linksOpenOutsideAndNothingElseNavigates() throws {
      let https = try #require(URL(string: "https://example.com/a?b=c"))
      let http = try #require(URL(string: "http://example.com/"))
      let mailto = try #require(URL(string: "mailto:bob@example.com"))
      #expect(
        MailWebView.decide(url: https, type: .linkActivated, targetsMainFrame: true)
          == .openExternally(https))
      #expect(
        MailWebView.decide(url: http, type: .linkActivated, targetsMainFrame: false)
          == .openExternally(http))
      #expect(
        MailWebView.decide(url: mailto, type: .linkActivated, targetsMainFrame: true)
          == .openExternally(mailto))
      for text in [
        "javascript:alert(1)", "file:///etc/passwd", "cid:part1", "data:text/html,<p>x",
        "ftp://example.com/", "x-apple-helpviewer://x", "about:blank",
      ] {
        let url = try #require(URL(string: text))
        #expect(
          MailWebView.decide(url: url, type: .linkActivated, targetsMainFrame: true) == .cancel,
          "\(text)")
      }
      // The app's own document goes ahead, in the main frame only.
      let blank = try #require(URL(string: "about:blank"))
      #expect(MailWebView.decide(url: blank, type: .other, targetsMainFrame: true) == .allow)
      #expect(MailWebView.decide(url: blank, type: .other, targetsMainFrame: false) == .cancel)
      // Every other navigation is cancelled and opens nothing: redirects and refreshes, frames,
      // forms, reloads, history, a `cid:` or `data:` document.
      for (text, type, mainFrame): (String, WKNavigationType, Bool) in [
        ("https://example.com/", .other, true), ("https://example.com/", .other, false),
        ("https://example.com/", .formSubmitted, true),
        ("https://example.com/", .formResubmitted, true), ("about:blank", .reload, true),
        ("about:blank", .backForward, true), ("cid:part1", .other, true),
        ("data:text/html,<p>x", .other, true), ("cid:part1", .other, false),
      ] {
        let url = try #require(URL(string: text))
        #expect(
          MailWebView.decide(url: url, type: type, targetsMainFrame: mainFrame) == .cancel,
          "\(text) \(type.rawValue)")
      }
      #expect(MailWebView.decide(url: nil, type: .other, targetsMainFrame: true) == .cancel)
    }

    @Test func theDelegateCancelsALinkClickAndHandsItToTheBrowser() throws {
      var opened: [URL] = []
      let delegate = MessageNavigationDelegate { opened.append($0) }
      let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
      let link = try #require(URL(string: "https://example.com/offer"))

      var decisions: [WKNavigationActionPolicy] = []
      delegate.webView(
        webView, decidePolicyFor: FakeNavigationAction(link, .linkActivated),
        decisionHandler: { decisions.append($0) })
      #expect(decisions == [.cancel])
      #expect(opened == [link])

      // A navigation that is not a click opens nothing.
      delegate.webView(
        webView, decidePolicyFor: FakeNavigationAction(link, .other),
        decisionHandler: { decisions.append($0) })
      #expect(decisions == [.cancel, .cancel])
      #expect(opened == [link])
    }

    @Test func inlinePartAddressesNameTheirContentID() throws {
      let url = try #require(URL(string: "cid:part1.abc%40example.com"))
      #expect(InlinePartHandler.contentID(of: url) == "part1.abc@example.com")
      #expect(InlinePartHandler.contentID(of: try #require(URL(string: "CID:x"))) == "x")
      #expect(InlinePartHandler.contentID(of: try #require(URL(string: "cid:"))) == nil)
      #expect(
        InlinePartHandler.contentID(of: try #require(URL(string: "https://example.com/"))) == nil)
    }

    @Test func theContextMenuKeepsOnlyItemsThatLoadNothing() {
      #expect(MailWebView.keptMenuItems.contains("WKMenuItemIdentifierCopy"))
      #expect(!MailWebView.keptMenuItems.contains("WKMenuItemIdentifierOpenLink"))
      #expect(!MailWebView.keptMenuItems.contains("WKMenuItemIdentifierDownloadImage"))
      #expect(!MailWebView.keptMenuItems.contains("WKMenuItemIdentifierReload"))
    }
  }

  /// A navigation action as WebKit hands it to the delegate, without a frame.
  final class FakeNavigationAction: WKNavigationAction {
    private let url: URL
    private let type: WKNavigationType

    init(_ url: URL, _ type: WKNavigationType) {
      self.url = url
      self.type = type
      super.init()
    }

    override var request: URLRequest { URLRequest(url: url) }
    override var navigationType: WKNavigationType { type }
    override var targetFrame: WKFrameInfo? { nil }
  }
#endif
