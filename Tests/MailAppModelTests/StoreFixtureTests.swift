import Foundation
import MailMeasurementSupport
import Testing

/// Builds the generated store of ``StoreMeasurementTests`` (``GeneratedStore``: the same
/// accounts, mailboxes and headers for the same count) and leaves it in place, for measurements
/// that open a store as the app does. Generate-only: it measures nothing. It runs only when asked
/// for, preferably in a release build (generating is faster):
///
///     MAIL_STORE_FIXTURE=<directory> MAIL_STORE_MEASURE_COUNT=100000 \
///       swift test -c release -Xswiftc -enable-testing --filter StoreFixture
///
/// It creates the directory if needed and writes `mail.sqlite` (and SQLite's files beside it)
/// there, with `MAIL_STORE_MEASURE_COUNT` messages (default 100,000, at least 2,000). It fails,
/// writing nothing, if the directory already holds a `mail.sqlite`.
@Suite(.enabled(if: !(ProcessInfo.processInfo.environment["MAIL_STORE_FIXTURE"] ?? "").isEmpty))
struct StoreFixtureTests {
  @Test func generateTheStore() async throws {
    let environment = ProcessInfo.processInfo.environment
    let path = try #require(environment["MAIL_STORE_FIXTURE"])
    let directory = URL(filePath: path, directoryHint: .isDirectory)
    let file = directory.appending(path: "mail.sqlite")
    try #require(
      !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)),
      "\(file.path(percentEncoded: false)) exists already: remove it or name another directory")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let count = GeneratedStore.messageCount(environment)
    var report = MeasurementReport(prefix: "fixture.c\(count)")
    _ = try await GeneratedStore.generate(count: count, at: file, into: &report)
    print("A generated store of \(count) messages is in \(file.path(percentEncoded: false))")
  }
}
