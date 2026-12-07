import Foundation
import MailModel
import MailTransportTestSupport
import NIOCore
import Synchronization
import Testing

@testable import MailIMAP

private let appendCapabilities = "IMAP4rev1 LITERAL+ UIDPLUS"

/// 2026-05-28 20:26:40 UTC.
private let receivedDate = Date(timeIntervalSince1970: 1_780_000_000)

/// A message of `lines` lines of 78 bytes each (with CRLF) after a short header, written to a
/// new temporary file. Big enough for several chunks with the default line count.
private func messageFile(lines: Int = 2_000) throws -> (URL, [UInt8]) {
  var text = "Subject: append test\r\nMessage-ID: <append@example.test>\r\n\r\n"
  for index in 0..<lines {
    let number = String(index)
    text += "line " + number + String(repeating: "x", count: 71 - number.count) + "\r\n"
  }
  let bytes = Array(text.utf8)
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("append-test-\(UUID().uuidString).eml")
  try Data(bytes).write(to: url)
  return (url, bytes)
}

/// Connects and logs in (no mailbox selected: APPEND needs none).
private func connect(_ server: ScriptedServer) async throws -> IMAPConnection {
  let connection = try await IMAPConnection.connect(
    server.configuration(), transport: PosixTransport(), clock: ManualClock().timeoutClock)
  try await connection.authenticate(.password(username: "alice", password: "secret"))
  return connection
}

extension ServerSession {
  /// Reads an APPEND command line and returns its tag and the text after the tag.
  fileprivate func readAppend() async throws -> (tag: String, command: String) {
    guard let line = try await readLine(), let space = line.firstIndex(of: " ") else {
      throw ScriptError(description: "connection ended, expected APPEND")
    }
    return (String(line[..<space]), String(line[line.index(after: space)...]))
  }

  /// Reads the literal of `count` bytes (whole lines) and the command's final CRLF; returns the
  /// literal.
  fileprivate func readLiteral(_ count: Int) async throws -> [UInt8] {
    var received: [UInt8] = []
    while received.count < count {
      guard let line = try await readLine() else {
        throw ScriptError(description: "connection ended inside the literal")
      }
      received += Array(line.utf8) + [13, 10]
    }
    guard try await readLine() == "" else {
      throw ScriptError(description: "no CRLF after the literal")
    }
    return received
  }
}

@Suite(.hangTimeLimit) struct AppendTests {
  @Test func appendStreamsTheFileAndReturnsAPPENDUID() async throws {
    let (file, bytes) = try messageFile()
    defer { try? FileManager.default.removeItem(at: file) }
    let received = ReceivedBytes()
    let server = try await ScriptedServer.start { session in
      try await session.greet(appendCapabilities)
      try await session.acceptLogin(capabilities: appendCapabilities)
      let (tag, command) = try await session.readAppend()
      guard command == "APPEND \"Sent\" (\\Seen) \"28-May-2026 20:26:40 +0000\" {\(bytes.count)}"
      else { throw ScriptError(description: "unexpected APPEND: \(command)") }
      try await session.send(lines: "+ go ahead")
      received.set(try await session.readLiteral(bytes.count))
      try await session.send(lines: "\(tag) OK [APPENDUID 77 12] Append completed")
      // The connection goes on: a second APPEND, without flags or date, and no APPENDUID.
      let (second, plain) = try await session.readAppend()
      guard plain == "APPEND \"Archive/2026\" {\(bytes.count)}" else {
        throw ScriptError(description: "unexpected APPEND: \(plain)")
      }
      try await session.send(lines: "+ go ahead")
      _ = try await session.readLiteral(bytes.count)
      try await session.send(lines: "\(second) OK Append completed")
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await connect(server)
    let appended = try await connection.append(
      messageAt: file, to: "Sent", flags: .seen, internalDate: receivedDate)
    #expect(appended == AppendedUID(uidValidity: 77, uid: 12))
    #expect(received.value == bytes)
    let plain = try await connection.append(messageAt: file, to: "Archive/2026")
    #expect(plain == nil)
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }

  @Test func anAPPENDUIDForSeveralMessagesIsNotTrusted() async throws {
    let (file, bytes) = try messageFile(lines: 3)
    defer { try? FileManager.default.removeItem(at: file) }
    let server = try await ScriptedServer.start { session in
      try await session.greet(appendCapabilities)
      try await session.acceptLogin(capabilities: appendCapabilities)
      let (tag, _) = try await session.readAppend()
      try await session.send(lines: "+ go ahead")
      _ = try await session.readLiteral(bytes.count)
      try await session.send(lines: "\(tag) OK [APPENDUID 77 12:13] Append completed")
      try await session.drain()
    }
    let connection = try await connect(server)
    #expect(try await connection.append(messageAt: file, to: "Sent") == nil)
    await connection.close()
    try await server.result()
  }

  @Test func aRefusalAfterTheMessageKeepsTheConnection() async throws {
    let (file, bytes) = try messageFile(lines: 3)
    defer { try? FileManager.default.removeItem(at: file) }
    let server = try await ScriptedServer.start { session in
      try await session.greet(appendCapabilities)
      try await session.acceptLogin(capabilities: appendCapabilities)
      let (tag, _) = try await session.readAppend()
      try await session.send(lines: "+ go ahead")
      _ = try await session.readLiteral(bytes.count)
      try await session.send(lines: "\(tag) NO [OVERQUOTA] Quota exceeded")
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await connect(server)
    do {
      _ = try await connection.append(messageAt: file, to: "Sent")
      Issue.record("the APPEND succeeded")
    } catch let IMAPError.commandFailed(command, response) {
      #expect(command == "APPEND")
      #expect(response.status == .no)
      #expect(response.code == "OVERQUOTA")
      #expect(response.text == "Quota exceeded")
    }
    #expect(await !connection.isClosed)
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }

  @Test func aRefusalBeforeTheMessageIsReportedAndClosesTheConnection() async throws {
    let (file, _) = try messageFile()
    defer { try? FileManager.default.removeItem(at: file) }
    let server = try await ScriptedServer.start { session in
      try await session.greet(appendCapabilities)
      try await session.acceptLogin(capabilities: appendCapabilities)
      let (tag, command) = try await session.readAppend()
      guard command.hasPrefix("APPEND \"Missing\"") else {
        throw ScriptError(description: "unexpected APPEND: \(command)")
      }
      // Refused before the continuation request: no byte of the message may follow.
      try await session.send(lines: "\(tag) NO [TRYCREATE] Mailbox doesn't exist: Missing")
      guard try await session.readLine() == nil else {
        throw ScriptError(description: "the client sent the message after the refusal")
      }
    }
    let connection = try await connect(server)
    do {
      _ = try await connection.append(messageAt: file, to: "Missing", flags: .seen)
      Issue.record("the APPEND succeeded")
    } catch let IMAPError.commandFailed(command, response) {
      #expect(command == "APPEND")
      #expect(response.status == .no)
      #expect(response.code == "TRYCREATE")
      #expect(response.text == "Mailbox doesn't exist: Missing")
    }
    #expect(await connection.isClosed)
    await #expect(throws: IMAPError.self) { try await connection.examine("INBOX") }
    try await server.result()
  }

  @Test func aRefusalInsideTheMessageIsReported() async throws {
    // About 8 MB: more than the sockets hold, so the client is still sending when the server
    // answers (the server stops reading).
    let (file, _) = try messageFile(lines: 100_000)
    defer { try? FileManager.default.removeItem(at: file) }
    let server = try await ScriptedServer.start { session in
      try await session.greet(appendCapabilities)
      try await session.acceptLogin(capabilities: appendCapabilities)
      let (tag, _) = try await session.readAppend()
      try await session.send(lines: "+ go ahead")
      for _ in 0..<10 { _ = try await session.readLine() }
      try await session.send(lines: "\(tag) BAD Literal too long")
    }
    let connection = try await connect(server)
    do {
      _ = try await connection.append(messageAt: file, to: "Sent")
      Issue.record("the APPEND succeeded")
    } catch let IMAPError.commandFailed(command, response) {
      #expect(command == "APPEND")
      #expect(response.status == .bad)
      #expect(response.text == "Literal too long")
    }
    #expect(await connection.isClosed)
    try await server.result()
  }

  @Test func aConnectionLostInsideTheMessageIsNotARefusal() async throws {
    let (file, _) = try messageFile(lines: 100_000)
    defer { try? FileManager.default.removeItem(at: file) }
    let server = try await ScriptedServer.start { session in
      try await session.greet(appendCapabilities)
      try await session.acceptLogin(capabilities: appendCapabilities)
      _ = try await session.readAppend()
      try await session.send(lines: "+ go ahead")
      for _ in 0..<10 { _ = try await session.readLine() }
      // Returning closes the connection in the middle of the literal.
    }
    let connection = try await connect(server)
    do {
      _ = try await connection.append(messageAt: file, to: "Sent")
      Issue.record("the APPEND succeeded")
    } catch {
      if case IMAPError.commandFailed = error {
        Issue.record("a lost connection was reported as a refusal: \(error)")
      }
    }
    #expect(await connection.isClosed)
    try await server.result()
  }

  /// The file changes after its size was announced (the server changes it before it asks for
  /// the message, while the client has read at most its first chunk): the APPEND fails, the
  /// connection is closed, and the command never ends, so nothing can be stored.
  private func appendOfAChangingFile(_ change: @escaping @Sendable (URL) throws -> Void)
    async throws
  {
    let (file, bytes) = try messageFile()
    defer { try? FileManager.default.removeItem(at: file) }
    #expect(bytes.count > 2 * IMAPConnection.appendChunkSize)
    let received = ReceivedBytes()
    let server = try await ScriptedServer.start { session in
      try await session.greet(appendCapabilities)
      try await session.acceptLogin(capabilities: appendCapabilities)
      let (tag, command) = try await session.readAppend()
      guard command == "APPEND \"Sent\" {\(bytes.count)}" else {
        throw ScriptError(description: "unexpected APPEND: \(command)")
      }
      try change(file)
      try await session.send(lines: "+ go ahead")
      var all: [UInt8] = []
      while let line = try? await session.readLine() {
        all += Array(line.utf8) + [13, 10]
        // A finished command is answered as a server would, so a client that finishes it
        // fails the test by its expectations rather than by waiting.
        if all.count == bytes.count + 2, line.isEmpty {
          try await session.send(lines: "\(tag) OK [APPENDUID 77 12] Append completed")
        }
      }
      received.set(all)
    }
    let connection = try await connect(server)
    do {
      _ = try await connection.append(messageAt: file, to: "Sent")
      Issue.record("the APPEND succeeded")
    } catch IMAPError.invalidArgument {
    }
    #expect(await connection.isClosed)
    await connection.close()
    try await server.result()
    // At most the announced bytes of the file as it was, and never the line end that would
    // finish the command.
    #expect(received.value.count <= bytes.count)
    #expect(received.value == Array(bytes.prefix(received.value.count)))
  }

  @Test func aFileThatShrinksWhileItIsSentIsAnErrorAndNothingIsStored() async throws {
    try await appendOfAChangingFile { file in
      let handle = try FileHandle(forWritingTo: file)
      try handle.truncate(atOffset: UInt64(IMAPConnection.appendChunkSize + 1_000))
      try handle.close()
    }
  }

  @Test func aFileThatGrowsWhileItIsSentIsAnErrorAndNothingIsStored() async throws {
    try await appendOfAChangingFile { file in
      let handle = try FileHandle(forWritingTo: file)
      try handle.seekToEnd()
      try handle.write(contentsOf: Data("An extra line.\r\n".utf8))
      try handle.close()
    }
  }

  @Test func aFileThatCannotBeSentSendsNothing() async throws {
    let empty = FileManager.default.temporaryDirectory
      .appendingPathComponent("append-test-\(UUID().uuidString).eml")
    try Data().write(to: empty)
    defer { try? FileManager.default.removeItem(at: empty) }
    let missing = empty.appendingPathExtension("missing")
    let server = try await ScriptedServer.start { session in
      try await session.greet(appendCapabilities)
      try await session.acceptLogin(capabilities: appendCapabilities)
      // Nothing was sent for the refused files: the next command is this EXAMINE.
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await connect(server)
    await #expect(throws: IMAPError.self) {
      try await connection.append(messageAt: empty, to: "Sent")
    }
    await #expect(throws: IMAPError.self) {
      try await connection.append(messageAt: missing, to: "Sent")
    }
    #expect(await !connection.isClosed)
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }
}

@Suite struct EarlyAnswerSnifferTests {
  private func scan(_ sniffer: EarlyAnswerSniffer, _ text: String) {
    sniffer.scan(ByteBuffer(string: text).readableBytesView)
  }

  @Test func keepsTheTaggedLineAcrossReadsAndSkipsLiterals() {
    let sniffer = EarlyAnswerSniffer()
    sniffer.arm(tag: "A5")
    // A literal holding a line that looks like the answer, split over reads.
    scan(sniffer, "* 1 FETCH (BODY[] {12}\r\nA5 NO ")
    scan(sniffer, "fake\r\n)\r\n+ go\r\nA5 NO [TRYCR")
    scan(sniffer, "EATE] missing\r\nA5 OK later\r\n")
    #expect(sniffer.disarm() == Array("A5 NO [TRYCREATE] missing\r\n".utf8))
    // Disarmed, nothing is kept.
    scan(sniffer, "A5 NO again\r\n")
    #expect(sniffer.disarm() == nil)
  }

  @Test func ignoresOtherTagsAndOverlongLines() {
    let sniffer = EarlyAnswerSniffer()
    sniffer.arm(tag: "A5")
    scan(sniffer, "A50 NO other\r\nA4 NO other\r\n")
    // An over-long line that announces a literal: the literal is still skipped.
    scan(
      sniffer,
      "* OK " + String(repeating: "y", count: EarlyAnswerSniffer.lineLimit * 2)
        + " {12}\r\nA5 NO fake\r\n")
    #expect(sniffer.disarm() == nil)
    #expect(EarlyAnswerSniffer.literalLength(Array("x {12}".utf8)) == 12)
    #expect(EarlyAnswerSniffer.literalLength(Array("x ~{3+}".utf8)) == 3)
    #expect(EarlyAnswerSniffer.literalLength(Array("x {}".utf8)) == nil)
    #expect(EarlyAnswerSniffer.literalLength(Array("x {1a}".utf8)) == nil)
  }
}

/// Bytes a script received, read by the test afterwards.
private final class ReceivedBytes: Sendable {
  private let bytes = Mutex<[UInt8]>([])
  func set(_ value: [UInt8]) { bytes.withLock { $0 = value } }
  var value: [UInt8] { bytes.withLock { $0 } }
}
