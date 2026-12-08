import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailTrace
import Testing

@testable import MailSync

/// The marks of sync: `sync.pass` around each pass of an account, with the number of mailboxes
/// listed, and one `sync.mailbox` inside it for each mailbox synced; every interval ends,
/// however the pass ends.
@Suite(.timeLimit(.minutes(1)))
struct SyncTraceTests {
  /// The sync marks recorded, in order.
  static func syncMarks(_ tracer: RecordingTracer) -> [RecordingTracer.Record] {
    tracer.records.filter { $0.point == .syncPass || $0.point == .syncMailbox }
  }

  @Test func onePassGivesSyncPassWithOneSyncMailboxPerMailbox() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let harness = try Harness(tracer: tracer)
    let server = scenarioServer()
    let account = try await harness.addAccount(server: server)

    try await harness.syncOnce(account)

    let stored = try await harness.database.mailboxes(of: account.id).count
    #expect(stored == 7)
    let marks = Self.syncMarks(tracer)
    // The pass begins first and ends last; every mailbox's interval is inside it.
    #expect(marks.first?.kind == .begin && marks.first?.point == .syncPass)
    #expect(marks.last?.kind == .end && marks.last?.point == .syncPass)
    let passes = tracer.intervals(of: .syncPass)
    #expect(passes.count == 1)
    #expect(passes.first?.endValue == stored)
    let mailboxes = tracer.intervals(of: .syncMailbox)
    #expect(mailboxes.count == stored)
    #expect(marks.dropFirst().dropLast().allSatisfy { $0.point == .syncMailbox })
    #expect(tracer.openIntervals.isEmpty)
  }

  @Test func aPassThatCannotListTheMailboxesEndsItsInterval() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let harness = try Harness(tracer: tracer)
    let server = scenarioServer()
    server.failNext(.listMailboxes, with: transient())
    let account = try await harness.addAccount(server: server)

    await #expect(throws: (any Error).self) { try await harness.syncOnce(account) }

    let passes = tracer.intervals(of: .syncPass)
    #expect(passes.count == 1)
    #expect(passes.first?.endValue == 0, "no mailbox listed")
    #expect(tracer.records(of: .syncMailbox).isEmpty)
    #expect(tracer.openIntervals.isEmpty)
  }

  @Test func aMailboxThatFailsEndsItsIntervalAndThePassGoesOn() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let harness = try Harness(tracer: tracer)
    let server = scenarioServer()
    server.failNext(.status, with: transient())
    let account = try await harness.addAccount(server: server)

    // The pass goes through every mailbox, then ends as incomplete.
    await #expect(throws: (any Error).self) { try await harness.syncOnce(account) }

    let stored = try await harness.database.mailboxes(of: account.id).count
    #expect(tracer.intervals(of: .syncPass).map(\.endValue) == [stored])
    #expect(tracer.intervals(of: .syncMailbox).count == stored)
    #expect(tracer.openIntervals.isEmpty)
  }

  @Test func stoppingTheEngineMidPassEndsThePassAndItsMailbox() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let harness = try Harness(tracer: tracer)
    let server = scenarioServer()
    server.hangNext(.fetchHeaders, afterElements: 1)
    try await harness.addAccount(server: server)
    await harness.engine.start()
    await server.waitForHangingCalls(1)
    #expect(tracer.openIntervals.map(\.point) == [.syncPass, .syncMailbox])

    await harness.engine.stop()

    #expect(tracer.intervals(of: .syncPass).count == 1)
    #expect(tracer.intervals(of: .syncMailbox).count == 1)
    #expect(tracer.openIntervals.isEmpty)
  }
}
