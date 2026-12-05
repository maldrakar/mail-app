import Foundation
import MailContent
import MailModel
import MailProvider
import MailProviderTestSupport
import Synchronization
import Testing

@testable import MailAppModel

/// The message list decodes the encoded-words sync stored as written once, when a page of rows
/// arrives, and only a bounded prefix of each header, however long; showing rows decodes
/// nothing. With a decoder that stands in for the system's, so it runs on every platform.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct StoredHeaderListTests {
  private let servers = Servers()
  private static let host = "imap.example.test"

  /// Knows one charset, `x-upper` (ASCII, upper-cased), and counts the calls and the bytes it
  /// is given.
  final class Counting: CharsetDecoder {
    private let counts = Mutex((calls: 0, bytes: 0))
    var calls: Int { counts.withLock { $0.calls } }
    var bytes: Int { counts.withLock { $0.bytes } }

    func decode(_ bytes: [UInt8], charset: String) -> String? {
      counts.withLock {
        $0.calls += 1
        $0.bytes += bytes.count
      }
      guard charset.lowercased() == "x-upper" else { return nil }
      return String(decoding: bytes, as: UTF8.self).uppercased()
    }
  }

  @Test func storedHeadersAreDecodedOncePerLoadAndBoundedPerRow() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let server = servers.add(Self.host, password: "secret")
    let word = "=?x-upper?q?abcdefgh?= "
    // A subject of a megabyte, as long as a server's response allows.
    let long = String(repeating: word, count: 1_000_000 / word.utf8.count)
    let headers = [
      (subject: "=?x-upper?q?short?=", name: "=?x-upper?q?sender?="),
      (subject: long, name: String(repeating: word, count: 10_000)),
      (subject: "Plain", name: "Plain Name"),
    ]
    for (index, header) in headers.enumerated() {
      let body = Data("Subject: x\r\n\r\nbody\r\n".utf8)
      server.append(
        MessageHeader(
          uid: 1, subject: header.subject,
          from: [EmailAddress(name: header.name, address: "sender@example.test")],
          receivedDate: servers.clock.now.addingTimeInterval(-Double(index + 1) * 60),
          size: Int64(body.count)),
        body: body, to: "INBOX")
    }
    let counting = Counting()
    var environment = servers.environment(.directory(directory.url))
    environment.additionalCharsets = counting
    let model = AppModel(environment: environment)
    await model.open()
    let form = model.makeAddAccountForm()
    form.emailAddress = "alice@example.test"
    form.host = Self.host
    form.password = "secret"
    await form.submit()
    guard case .added(let account) = form.state else {
      Issue.record("not added: \(form.state)")
      return
    }
    await model.startSync()
    await until { (model.syncStatus.accounts[account.id]?.bodies.completedRuns ?? 0) >= 1 }
    await until { model.mailboxes[account.id]?.first?.totalCount == headers.count }
    // Sync decodes with the built-in tables only: the decoder has not been asked yet.
    #expect(counting.calls == 0)

    let inbox = try #require(model.mailboxes[account.id]?.first)
    model.selectMailbox(inbox.id)
    let list = try #require(model.messageList)
    await until { !list.isLoading }
    try #require(list.messages.count == headers.count)
    let rows = list.messages.map { (MessageList.subject(of: $0), MessageList.sender(of: $0)) }
    #expect(rows[0] == ("SHORT", "SENDER"))
    #expect(rows[1].0.hasPrefix("ABCDEFGHABCDEFGH"))
    #expect(rows[1].1.hasPrefix("ABCDEFGHABCDEFGH"))
    #expect(rows[2] == ("Plain", "Plain Name"))

    // Each row cost at most its bounded prefixes, not the megabyte.
    let calls = counting.calls
    let bytes = counting.bytes
    #expect(calls > 0)
    #expect(
      bytes <= headers.count * (StoredHeaderText.subjectLimit + StoredHeaderText.nameLimit),
      "\(bytes)")

    // Showing the rows again decodes nothing.
    for _ in 0..<100 {
      for message in list.messages {
        _ = MessageList.subject(of: message)
        _ = MessageList.sender(of: message)
      }
    }
    #expect(counting.calls == calls)
    #expect(counting.bytes == bytes)
  }
}
