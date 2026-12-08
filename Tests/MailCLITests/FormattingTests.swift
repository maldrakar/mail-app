import Foundation
import MailCredentials
import MailModel
import Testing

@testable import MailCLI

@Suite struct TextWidthTests {
  @Test func columnsOfScripts() {
    #expect(TextWidth.columns("hello") == 5)
    #expect(TextWidth.columns("Привет") == 6)
    #expect(TextWidth.columns("会議") == 4)
    #expect(TextWidth.columns("한국어") == 6)
    #expect(TextWidth.columns("ｆｕｌｌ") == 8)
    #expect(TextWidth.columns("📬") == 2)
    #expect(TextWidth.columns("👩‍👩‍👧") == 2)
    // e + combining acute accent is one column.
    #expect(TextWidth.columns("e\u{301}") == 1)
    #expect(TextWidth.columns("\u{200B}") == 0)
  }

  @Test func truncationRespectsWideCharacters() {
    #expect(TextWidth.truncate("short", to: 10) == "short")
    #expect(TextWidth.truncate("Привет, мир", to: 7) == "Привет…")
    #expect(TextWidth.truncate("会議の議事録", to: 6) == "会議…")
    #expect(TextWidth.columns(TextWidth.truncate("会議の議事録", to: 6)) == 5)
    #expect(TextWidth.truncate("abc", to: 1) == "…")
    #expect(TextWidth.truncate("abc", to: 0) == "")
  }

  @Test func sanitizingRemovesTerminalControl() {
    #expect(TextWidth.sanitize("a\u{1B}[2Jb\tc\r\nd\u{7}") == "a [2Jb c  d ")
    #expect(TextWidth.sanitize("x\u{202E}y\u{2066}z") == "xyz")
    #expect(TextWidth.sanitize("Привет 👩‍👩‍👧") == "Привет 👩‍👩‍👧")
    #expect(TextWidth.sanitize("a\nb\u{0B}c\u{0C}d\u{85}e\u{2028}f\u{2029}g") == "a b c d e f g")
  }

  @Test func humanTextShowsOnlyItsOwnLineBreaks() {
    let value = "x\ny\u{1B}[2J"
    let inner: HumanText = "three \(value)"
    let text: HumanText = "One \(value).\nTwo " + "\(inner)."
    #expect(text.shown == "One x y [2J.\nTwo three x y [2J.")
    #expect(text.raw == "One \(value).\nTwo three \(value).")
    let styled: HumanText = "\("error", style: .red): \(value)"
    #expect(styled.rendered(colors: true) == "\u{1B}[31merror\u{1B}[0m: x y [2J")
    #expect(HumanText(parserMessage: "Usage:\n  x\u{1B}y").shown == "Usage:\n  x y")
  }

  @Test func tablesAlignAndShrinkFlexibleColumns() {
    var table = Table(columns: [
      .init(header: "A"), .init(header: "TEXT", flexible: true, minimum: 4),
      .init(header: "N", alignRight: true),
    ])
    table.append([Cell("x"), Cell("Длинный текст здесь"), Cell("12")])
    table.append([Cell("yy"), Cell("短い"), Cell("3")])
    let wide = table.render(width: nil, colors: false)
    #expect(
      wide == """
        A   TEXT                  N
        x   Длинный текст здесь  12
        yy  短い                  3

        """)
    let narrow = table.render(width: 16, colors: false)
    for line in narrow.split(separator: "\n") {
      #expect(TextWidth.columns(String(line)) <= 16)
    }
    #expect(narrow.contains("x   Длинный…  12"))
    #expect(table.render(width: nil, colors: true).contains("\u{1B}[1mTEXT\u{1B}[0m"))
  }

  @Test func terminalCapabilitiesFollowTheEnvironment() {
    let plain = TerminalInfo(
      outputIsTerminal: false, inputIsTerminal: false, windowWidth: nil,
      variables: ["TERM": "xterm"])
    #expect(!plain.colors && !plain.cursorControl && plain.width == nil)
    let terminal = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: true, windowWidth: 120,
      variables: ["TERM": "xterm-256color"])
    #expect(terminal.colors && terminal.cursorControl && terminal.width == 120)
    let noColor = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: true, windowWidth: nil,
      variables: ["TERM": "xterm", "NO_COLOR": "1", "COLUMNS": "90"])
    #expect(!noColor.colors && noColor.cursorControl && noColor.width == 90)
    let dumb = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: false, windowWidth: nil,
      variables: ["TERM": "dumb"])
    #expect(!dumb.colors && !dumb.cursorControl && dumb.width == 80)
    let emptyNoColor = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: false, windowWidth: 70,
      variables: ["TERM": "xterm", "NO_COLOR": ""])
    #expect(emptyNoColor.colors)
  }

  @Test func colorsAreOffWithoutATerminal() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a")
    let result = await harness.run(["status"])
    #expect(!result.output.contains("\u{1B}"))
  }
}

@Suite struct DataDirectoryTests {
  @Test func theDatabaseAndItsDirectoryAreOwnerOnly() async throws {
    let harness = try Harness(keepsDatabaseOpen: false)
    let result = await harness.run(["account", "list"])
    #expect(result.status == 0)
    let manager = FileManager.default
    let directory = try manager.attributesOfItem(atPath: harness.dataDirectory.path)
    #expect(permissions(directory) == 0o700)
    let names = try manager.contentsOfDirectory(atPath: harness.dataDirectory.path)
    #expect(names.contains(AppIdentity.databaseFileName))
    for name in names {
      let attributes = try manager.attributesOfItem(
        atPath: harness.dataDirectory.appendingPathComponent(name).path)
      #expect(permissions(attributes) == 0o600, "\(name)")
    }
  }

  @Test func defaultLocationPerPlatform() {
    let home = URL(fileURLWithPath: "/home/someone", isDirectory: true)
    let url = DataDirectory.defaultURL(home: home, variables: ["XDG_DATA_HOME": "/xdg"])
    #if os(macOS)
      #expect(url.path == "/home/someone/Library/Application Support/\(AppIdentity.name)")
    #else
      #expect(url.path == "/xdg/\(AppIdentity.name)")
      #expect(
        DataDirectory.defaultURL(home: home, variables: [:]).path
          == "/home/someone/.local/share/\(AppIdentity.name)")
    #endif
    #expect(
      DataDirectory.resolve("~/mail", home: home, variables: [:]).path == "/home/someone/mail")
    #expect(DataDirectory.resolve("/abs/dir", home: home, variables: [:]).path == "/abs/dir")
  }
}

// Built and run only with -Xswiftc -DMAIL_APP_TEST_CREDENTIALS (scripts/integration.sh).
#if MAIL_APP_TEST_CREDENTIALS
  @Suite struct InsecureTestCredentialStoreTests {
    @Test func secretsSurviveAcrossInstancesInAnOwnerOnlyFile() async throws {
      let path = FileManager.default.temporaryDirectory.appendingPathComponent(
        "creds-\(UUID().uuidString).json"
      ).path
      defer { try? FileManager.default.removeItem(atPath: path) }
      let account = AccountID()
      try await InsecureTestCredentialStore(path: path).setSecret(.appPassword("pw"), for: account)
      let reopened = try InsecureTestCredentialStore(path: path)
      #expect(try await reopened.secret(for: account) == .appPassword("pw"))
      let attributes = try FileManager.default.attributesOfItem(atPath: path)
      #expect(permissions(attributes) == 0o600)
      try await reopened.deleteSecret(for: account)
      #expect(try await reopened.secret(for: account) == nil)
      #expect(throws: CLIError.self) { try InsecureTestCredentialStore(path: "relative.json") }
    }

    @Test func aLeftoverTemporaryFileWithWidePermissionsIsNotReused() async throws {
      let path = FileManager.default.temporaryDirectory.appendingPathComponent(
        "creds-\(UUID().uuidString).json"
      ).path
      defer {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".tmp")
      }
      #expect(
        FileManager.default.createFile(
          atPath: path + ".tmp", contents: Data("old".utf8),
          attributes: [.posixPermissions: 0o644]))
      try await InsecureTestCredentialStore(path: path).setSecret(.password("pw"), for: AccountID())
      #expect(permissions(try FileManager.default.attributesOfItem(atPath: path)) == 0o600)
      #expect(!FileManager.default.fileExists(atPath: path + ".tmp"))
    }

    @Test func itIsSelectedOnlyByItsVariableAndSaysSo() throws {
      let directory = FileManager.default.temporaryDirectory
      let warnings = CapturedOutput()
      let path = directory.appendingPathComponent("creds-\(UUID().uuidString).json").path
      let store = try CredentialStores.live(
        dataDirectory: directory, variables: [CredentialStores.testStoreVariable: path],
        warn: { warnings.write($0) })
      #expect(store is InsecureTestCredentialStore)
      #expect(warnings.text.contains("WARNING"))
      #if canImport(Security)
        let real = try CredentialStores.live(
          dataDirectory: directory, variables: [:], warn: { warnings.write($0) })
        #expect(!(real is InsecureTestCredentialStore))
      #else
        #expect(throws: CLIError.self) {
          try CredentialStores.live(dataDirectory: directory, variables: [:], warn: { _ in })
        }
      #endif
    }
  }

  @Suite struct TestTrustRootsTests {
    @Test func theSystemIsTrustedUnlessTheVariableNamesAFile() {
      let warnings = CapturedOutput()
      let options = TestTrustRoots.imapOptions(variables: [:]) { warnings.write($0) }
      #expect(options.trustRoots == .system)
      #expect(warnings.text.isEmpty)
    }

    @Test func theFileReplacesTheSystemsRootsAndSaysSo() throws {
      let path = FileManager.default.temporaryDirectory.appendingPathComponent(
        "roots-\(UUID().uuidString).pem"
      ).path
      defer { try? FileManager.default.removeItem(atPath: path) }
      let pem = Data("-----BEGIN CERTIFICATE-----\n".utf8)
      #expect(FileManager.default.createFile(atPath: path, contents: pem))
      let warnings = CapturedOutput()
      let options = TestTrustRoots.imapOptions(variables: [TestTrustRoots.variable: path]) {
        warnings.write($0)
      }
      #expect(options.trustRoots == .pemCertificates(pem))
      #expect(warnings.text.contains("WARNING"))
    }

    @Test func anUnreadableFileTrustsNothing() {
      let warnings = CapturedOutput()
      let options = TestTrustRoots.imapOptions(
        variables: [TestTrustRoots.variable: "/nonexistent/\(UUID().uuidString).pem"]
      ) { warnings.write($0) }
      #expect(options.trustRoots == .pemCertificates(Data()))
      #expect(warnings.text.contains("unreadable"))
    }
  }
#endif
