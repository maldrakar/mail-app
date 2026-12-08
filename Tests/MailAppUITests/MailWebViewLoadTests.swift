// Apple-only (0019): without WebKit (Linux) this file is empty.
#if canImport(WebKit) && canImport(AppKit) && canImport(Network)
  import AppKit
  import Foundation
  import MailAppModel
  import MailTrace
  import Network
  import Testing
  import WebKit

  @testable import MailAppUI

  /// The message web view loading a hostile document, against HTTP servers on the loopback
  /// interface inside the test: with remote images off it reaches no server at all; with them
  /// on, it requests images only (no style sheet, font, frame, script, prefetch or
  /// preconnection).
  ///
  /// Opt-in (`MAIL_WEBVIEW_TESTS=1`), never part of `scripts/check.sh`: it starts WebKit's
  /// processes and waits for real loads. The hostile document is given to the web view as it
  /// is, without the sanitiser or the document's own content security policy, so that the web
  /// view's configuration and content rules are tested alone. Content rules do not apply to
  /// `data:` addresses, so one more test loads a document as the app makes it, with its policy,
  /// and checks that `data:` style sheets are not applied there.
  @MainActor
  @Suite(
    .serialized, .timeLimit(.minutes(2)),
    .enabled(if: ProcessInfo.processInfo.environment["MAIL_WEBVIEW_TESTS"] == "1"))
  struct MailWebViewLoadTests {
    /// The paths of the hostile document whose loads are images.
    static let imagePaths: Set<String> = [
      "/img.gif", "/css-image.gif", "/poster.gif", "/input.gif", "/srcset.gif",
      "/picture.gif", "/favicon.ico", "/lazy.gif",
      // An SVG image, which WebKit loads as an image: no scripts, nothing it refers to.
      "/svg-image.svg",
    ]

    /// Two elements, each coloured rgb(1, 2, 3) only by a `data:` style sheet: one linked, one
    /// imported; and an image from a `data:` address.
    nonisolated static let dataStyleSheets = """
      <link rel="stylesheet" href="data:text/css,%23linked%7Bcolor:rgb(1,2,3)%7D">
      <style>@import url("data:text/css,%23imported%7Bcolor:rgb(1,2,3)%7D");</style>
      <p id="linked">linked</p><p id="imported">imported</p>
      <img id="inline" src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7">
      """

    /// A document as the app shows it (``MailAppModel/ReadingDocument/html(_:remoteImages:)``,
    /// with its content security policy) with ``dataStyleSheets``.
    nonisolated static func appDocument(_ base: String, preconnect: String) -> String {
      ReadingDocument.html(
        "<html><head></head><body><p>Hostile document</p>\(dataStyleSheets)"
          + "<img src=\"\(base)/img.gif\" width=\"1\" height=\"1\"></body></html>",
        remoteImages: true)
    }

    nonisolated static func document(_ base: String, preconnect: String) -> String {
      """
      <!doctype html>
      <html><head>
      <meta http-equiv="refresh" content="0; url=\(base)/refresh">
      <link rel="stylesheet" href="\(base)/style.css">
      <link rel="prefetch" href="\(base)/prefetch">
      <link rel="preload" href="\(base)/preload.css" as="style">
      <link rel="modulepreload" href="\(base)/module.js">
      <link rel="prerender" href="\(base)/prerender">
      <link rel="preconnect" href="\(preconnect)">
      <link rel="dns-prefetch" href="\(preconnect)">
      <link rel="icon" href="\(base)/favicon.ico">
      <link rel="manifest" href="\(base)/manifest.json">
      <style>
      @import url("\(base)/import.css");
      @font-face { font-family: Hostile; src: url("\(base)/font.woff"); }
      body { font-family: Hostile; background-image: url("\(base)/css-image.gif"); }
      </style>
      <script src="\(base)/script.js"></script>
      <script>fetch("\(base)/fetch");</script>
      </head><body>
      <p>Hostile document</p>
      \(dataStyleSheets)
      <img src="\(base)/img.gif" width="1" height="1">
      <img srcset="\(base)/srcset.gif 1x" width="1" height="1">
      <img src="\(base)/lazy.gif" loading="lazy" width="1" height="1">
      <picture><source srcset="\(base)/picture.gif"><img width="1" height="1"></picture>
      <iframe src="\(base)/frame.html"></iframe>
      <object data="\(base)/object.html"></object>
      <embed src="\(base)/embed.swf">
      <video poster="\(base)/poster.gif" src="\(base)/video.mp4" preload="auto"></video>
      <audio src="\(base)/audio.mp3" preload="auto"></audio>
      <a href="\(base)/link" ping="\(base)/ping">a link</a>
      <form action="\(base)/form"><input type="image" src="\(base)/input.gif"></form>
      <svg><image href="\(base)/svg-image.svg" width="1" height="1"/></svg>
      </body></html>
      """
    }

    private func load(
      remoteImages: Bool,
      document: (_ base: String, _ preconnect: String) -> String = Self.document
    ) async throws -> (
      requests: [String], preconnections: Int, opened: [URL], dataStyleColors: [String]
    ) {
      let server = LoopbackServer()
      let other = LoopbackServer()
      defer {
        server.stop()
        other.stop()
      }
      let port = try await server.start()
      let otherPort = try await other.start()
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
        "MailWebViewLoadTests-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: folder) }
      let store = try #require(WKContentRuleListStore(url: folder))
      let lists = try await MailWebView.compileRuleLists(in: store)

      var opened: [URL] = []
      let navigation = MessageNavigationDelegate { opened.append($0) }
      let handler = InlinePartHandler()
      let webView = MailWebView.makeWebView(
        configuration: MailWebView.configuration(inlineParts: handler),
        ruleList: lists.list(remoteImages: remoteImages))
      webView.navigationDelegate = navigation
      // In a window, so that the page lays out and lazy content is in view.
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 800, height: 2000), styleMask: [.borderless],
        backing: .buffered, defer: true)
      // Owned by this function: closing it must not release it as well.
      window.isReleasedWhenClosed = false
      window.contentView = webView
      defer {
        webView.stopLoading()
        window.contentView = nil
        window.close()
      }

      let html = document("http://127.0.0.1:\(port)", "http://127.0.0.1:\(otherPort)")
      // Marked as the app marks it: `webview.load` ends with 0 once the document is shown.
      let tracer = RecordingTracer()
      var shown: [Bool] = []
      let interval = tracer.begin(.webviewLoad, value: html.utf8.count)
      navigation.documentLoad = MessageNavigationDelegate.DocumentLoad(
        navigation: webView.loadHTMLString(html, baseURL: nil), interval: interval,
        tracer: tracer, loaded: { shown.append($0) })
      try await finishLoading(webView)
      // Late loads (lazy images, prefetches) have a moment more.
      try await Task.sleep(for: .seconds(2))
      #expect(shown == [true])
      #expect(tracer.intervals(of: .webviewLoad).map(\.endValue) == [0])
      #expect(tracer.openIntervals.isEmpty)

      // The document is shown (the rules did not block it), and its `data:` image decoded.
      let text = try await webView.evaluateJavaScript("document.body.innerText") as? String
      #expect(text?.contains("Hostile document") == true)
      let width = try await webView.evaluateJavaScript(
        "document.getElementById('inline').naturalWidth")
      #expect((width as? NSNumber)?.intValue == 1, "the data: image did not load")
      #expect(webView.url?.absoluteString == "about:blank", "the refresh navigated")
      var colors: [String] = []
      for id in ["linked", "imported"] {
        let color = try await webView.evaluateJavaScript(
          "getComputedStyle(document.getElementById('\(id)')).color")
        colors.append(color as? String ?? "none")
      }
      return (server.requests, other.connections, opened, colors)
    }

    /// Returns once the web view has finished loading, or records an issue after 20 seconds.
    private func finishLoading(_ webView: WKWebView) async throws {
      let deadline = ContinuousClock.now + .seconds(20)
      try await Task.sleep(for: .milliseconds(200))
      while webView.isLoading {
        guard ContinuousClock.now < deadline else {
          Issue.record("the page did not finish loading in 20 seconds")
          return
        }
        try await Task.sleep(for: .milliseconds(50))
      }
    }

    @Test func withRemoteImagesOffNothingIsRequested() async throws {
      let result = try await load(remoteImages: false)
      #expect(result.requests == [])
      #expect(result.preconnections == 0)
      #expect(result.opened == [])
      // Content rules do not apply to `data:` addresses: what a `data:` style sheet does in a
      // document without the app's content security policy is reported, not required.
      print("Colours from data: style sheets without the app's policy: \(result.dataStyleColors)")
    }

    @Test func withRemoteImagesOnOnlyImagesAreRequested() async throws {
      let result = try await load(remoteImages: true)
      print("Requested with remote images on: \(result.requests.sorted())")
      #expect(result.requests.contains("/img.gif"), "requests: \(result.requests)")
      // A style sheet's image is an image too: it loads with remote images on.
      #expect(result.requests.contains("/css-image.gif"), "requests: \(result.requests)")
      let others = result.requests.filter { !Self.imagePaths.contains($0) }
      #expect(others == [], "requests other than images: \(others)")
      #expect(result.preconnections == 0)
      #expect(result.opened == [])
    }

    @Test func inTheAppsDocumentADataStyleSheetIsNotApplied() async throws {
      let result = try await load(remoteImages: true, document: Self.appDocument)
      #expect(result.requests == ["/img.gif"])
      #expect(result.preconnections == 0)
      #expect(!result.dataStyleColors.contains("rgb(1, 2, 3)"), "\(result.dataStyleColors)")
      #expect(result.dataStyleColors.count == 2)
    }
  }

  /// An HTTP server on 127.0.0.1 that answers every request with a tiny body of the type its
  /// path suggests, closes each connection, and records the paths and connections.
  final class LoopbackServer: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var accepted = 0
    private var started = false
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "MailWebViewLoadTests.server")

    /// The paths requested, in order.
    var requests: [String] { lock.withLock { recorded } }
    /// The connections accepted, with a request or not.
    var connections: Int { lock.withLock { accepted } }

    static let gif =
      Data(
        base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7") ?? Data()

    /// Starts listening and returns the port.
    func start() async throws -> UInt16 {
      let parameters = NWParameters.tcp
      parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
      let listener = try NWListener(using: parameters)
      self.listener = listener
      listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
      return try await withCheckedThrowingContinuation { continuation in
        listener.stateUpdateHandler = { [weak self] state in
          guard let self else { return }
          let result: Result<UInt16, any Error>
          switch state {
          case .ready: result = .success(listener.port?.rawValue ?? 0)
          case .failed(let error): result = .failure(error)
          default: return
          }
          let first = lock.withLock {
            defer { started = true }
            return !started
          }
          if first { continuation.resume(with: result) }
        }
        listener.start(queue: queue)
      }
    }

    func stop() {
      listener?.cancel()
    }

    private func accept(_ connection: NWConnection) {
      lock.withLock { accepted += 1 }
      connection.start(queue: queue)
      receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
        [weak self] data, _, complete, error in
        guard let self else { return }
        var buffer = buffer
        if let data { buffer.append(data) }
        if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
          let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
          let line = head.split(separator: "\r\n").first ?? ""
          let parts = line.split(separator: " ")
          let path = parts.count > 1 ? String(parts[1]) : String(line)
          lock.withLock { recorded.append(path) }
          respond(connection, path: path)
        } else if complete || error != nil {
          connection.cancel()
        } else {
          receive(connection, buffer)
        }
      }
    }

    private func respond(_ connection: NWConnection, path: String) {
      let body: Data
      let type: String
      if path.hasSuffix(".gif") || path.hasSuffix(".ico") {
        (body, type) = (Self.gif, "image/gif")
      } else if path.hasSuffix(".css") {
        (body, type) = (Data("body{background:url(/from-css.gif)}".utf8), "text/css")
      } else if path.hasSuffix(".js") {
        (body, type) = (Data("fetch('/from-script')".utf8), "text/javascript")
      } else {
        (body, type) = (Data("<p>page</p>".utf8), "text/html")
      }
      var response = Data(
        ("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
          + "Connection: close\r\n\r\n").utf8)
      response.append(body)
      connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
  }
#endif
