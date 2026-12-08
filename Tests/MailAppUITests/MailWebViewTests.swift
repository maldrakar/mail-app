// Apple-only (0019): without WebKit (Linux) this target is empty.
#if canImport(WebKit) && canImport(AppKit)
  import AppKit
  import Foundation
  import MailAppModel
  import MailTrace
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

    /// The document's load ends once: `webview.load` with 0 when finished, 1 when failed, 2 when
    /// the web view went away first; only the first two say whether it was shown. (A navigation
    /// cannot be made without loading, so every load here has none, which matches any; the
    /// opt-in load tests match a real one.)
    @Test func theDelegateEndsTheDocumentsLoadOnce() {
      let tracer = RecordingTracer(now: { .zero })
      let delegate = MessageNavigationDelegate { _ in }
      let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
      var shown: [Bool] = []
      func start() {
        delegate.documentLoad = MessageNavigationDelegate.DocumentLoad(
          navigation: nil, interval: tracer.begin(.webviewLoad, value: 120), tracer: tracer,
          loaded: { shown.append($0) })
      }

      start()
      #expect(tracer.openIntervals.map(\.point) == [.webviewLoad])
      delegate.webView(webView, didFinish: nil)
      delegate.webView(webView, didFinish: nil)
      delegate.abandonDocumentLoad()
      #expect(shown == [true])

      start()
      delegate.webView(webView, didFail: nil, withError: URLError(.cancelled))
      delegate.webView(webView, didFinish: nil)
      #expect(shown == [true, false])

      start()
      delegate.webView(webView, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))
      #expect(shown == [true, false, false])

      start()
      delegate.abandonDocumentLoad()
      delegate.webView(webView, didFinish: nil)
      #expect(shown == [true, false, false])

      #expect(tracer.intervals(of: .webviewLoad).map(\.beginValue) == [120, 120, 120, 120])
      #expect(tracer.intervals(of: .webviewLoad).map(\.endValue) == [0, 1, 1, 2])
      #expect(tracer.openIntervals.isEmpty)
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

    /// The handler looks a part up by the address as written: the lookup takes the scheme off
    /// once, so `cid:cid:x` asks for the Content-ID `cid:x`, not `x`.
    @Test func inlinePartAddressesAreLookedUpAsWritten() throws {
      for address in ["cid:part1.abc%40example.com", "CID:x", "cid:cid:x", "cid:%3Cx%3E"] {
        let url = try #require(URL(string: address))
        #expect(InlinePartHandler.address(of: url) == address)
      }
      #expect(InlinePartHandler.address(of: try #require(URL(string: "cid:"))) == nil)
      #expect(
        InlinePartHandler.address(of: try #require(URL(string: "https://example.com/"))) == nil)
    }

    @Test func theContextMenuKeepsOnlyItemsThatStayOnTheMac() {
      #expect(
        MailWebView.keptMenuItems == [
          "WKMenuItemIdentifierCopy", "WKMenuItemIdentifierCopyLink",
          "WKMenuItemIdentifierCopyImage", "WKMenuItemIdentifierSpeechMenu",
        ])
      for removed in [
        "OpenLink", "DownloadImage", "Reload", "LookUp", "Translate", "ShareMenu",
      ] {
        #expect(!MailWebView.keptMenuItems.contains("WKMenuItemIdentifier" + removed))
      }
    }

    @Test func webDocumentsAndMacroDocumentsAreOnlySaved() {
      for name in [
        "page.html", "page.HTM", "a.svg", "w.webarchive", "x.xml", "s.xsl", "doc.docm",
        "book.xlsm", "addin.xlam", "deck.pptm", "start.jnlp", "site.webbookmark",
        "profile.mobileprovision", "mail.mhtml",
      ] {
        #expect(!AttachmentOpening.opens(name), "\(name)")
      }
      for name in ["report.pdf", "photo.jpeg", "notes.txt", "sheet.xlsx", "letter.docx"] {
        #expect(AttachmentOpening.opens(name), "\(name)")
      }
    }

    @Test func webTypesAreRefusedByTheirSystemTypeToo() {
      // By the system's type alone, without the model's list of extensions.
      for name in ["page.html", "a.svg", "w.webarchive", "x.xml", "feed.rss", "p.xhtml"] {
        #expect(AttachmentOpening.runsCode(name), "\(name)")
      }
      #expect(!AttachmentOpening.runsCode("report.pdf"))
    }

    @Test func onlyAFileSeenWhenSaveWasClickedAndWhenValidatedIsReplaced() {
      let file = URL(fileURLWithPath: "/folder/a.txt")
      let other = URL(fileURLWithPath: "/folder/b.txt")
      let identity = FileIdentity(of: URL(fileURLWithPath: "/etc/hosts"))
      typealias Note = ConfirmationNotes.Note
      func confirmed(_ entered: Note?, _ validated: Note?) -> ConfirmedItem {
        ConfirmationNotes.confirmed(file, entered: entered, validated: validated)
      }
      if let identity {
        let seen = Note(file: file, item: .file(identity))
        #expect(confirmed(seen, seen) == .file(identity))
        // Appeared between the click and the validation: the panel did not ask about it.
        #expect(confirmed(Note(file: file, item: .nothing), seen) == .nothing)
        // Seen for another name, or not at all.
        #expect(confirmed(Note(file: other, item: .file(identity)), seen) == .nothing)
        #expect(confirmed(nil, seen) == .nothing)
      }
      #expect(confirmed(Note(file: file, item: .notAFile), nil) == .notAFile)
      #expect(confirmed(nil, Note(file: file, item: .notAFile)) == .notAFile)
      #expect(confirmed(nil, nil) == .nothing)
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
