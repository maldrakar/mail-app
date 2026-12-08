// Apple-only (0019): without AppKit (Linux) this file is empty.
#if canImport(SwiftUI) && canImport(AppKit) && canImport(WebKit)
  import Foundation
  import MailAppModel
  import MailCredentials
  import MailTrace
  import Testing

  @testable import MailAppUI

  /// The app's instrumentation, without launching it: how its arguments choose a launch, the
  /// environment each launch gets, and what the measurement mode reads from the system.
  struct AppInstrumentationTests {
    static let app = "/Applications/MailApp.app/Contents/MacOS/MailApp"
    static let subsystem = "io.maldrakar.mail-app.tests"
    static let sandboxed = ["APP_SANDBOX_CONTAINER_ID": "io.maldrakar.mail-app"]

    @Test func withoutTheSwitchesTheLaunchIsAUsers() {
      let instrumentation = AppInstrumentation(
        arguments: [Self.app, "-ApplePersistenceIgnoreState", "YES"], subsystem: Self.subsystem)
      #expect(instrumentation.launch == .normal)
      #expect(instrumentation.recording == nil)
    }

    @Test func theMeasurementSwitchesRecordEveryMarkFromTheProcesssStart() throws {
      let instrumentation = AppInstrumentation(
        arguments: [Self.app, "-MailMeasure", "launch", "-MailMeasureStore", "c100000"],
        subsystem: Self.subsystem)
      #expect(
        instrumentation.launch
          == .measurement(MeasurementLaunch(mode: .launch, storeName: "c100000")))
      let recording = try #require(instrumentation.recording)

      instrumentation.tracer.event(.launchWindow)
      let interval = instrumentation.tracer.begin(.storeOpen)
      instrumentation.tracer.end(interval)

      #expect(recording.records.map(\.point) == [.launchWindow, .storeOpen, .storeOpen])
      // Times from the process's start, which was before this test.
      #expect(recording.records.allSatisfy { $0.time > .zero })
      #expect(recording.records.map(\.time) == recording.records.map(\.time).sorted())
    }

    @Test func switchesThatCannotBeUsedFailTheLaunch() {
      let instrumentation = AppInstrumentation(
        arguments: [Self.app, "-MailMeasure", "launch", "-MailMeasureStore", "../Library"],
        subsystem: Self.subsystem)
      guard case .failed(let reason) = instrumentation.launch else {
        Issue.record("not failed: \(instrumentation.launch)")
        return
      }
      #expect(reason.contains("-MailMeasureStore"))
      #expect(instrumentation.recording == nil)
    }

    @Test func theProcesssStartTimeAndPeakMemoryCanBeRead() throws {
      let sinceStart = try #require(AppInstrumentation.timeSinceProcessStart())
      #expect(sinceStart > .zero)
      #expect(sinceStart < .seconds(86_400))
      #expect(AppInstrumentation.peakMemoryBytes() > 1_048_576)
    }

    @Test func aMeasurementGetsItsOwnStoreNoSyncAndNoSecrets() {
      let measurement = MeasurementLaunch(mode: .launch, storeName: "c100000")
      let tracer = RecordingTracer()
      let environment = MailAppEnvironment.live(
        identifier: "io.maldrakar.mail-app", processEnvironment: Self.sandboxed,
        launch: .measurement(measurement), tracer: tracer)

      #expect(
        environment.store
          == .directory(measurement.storeDirectory(in: URL.applicationSupportDirectory)))
      #expect(environment.dataDirectory?.lastPathComponent == "c100000")
      #expect(
        environment.dataDirectory?.deletingLastPathComponent().lastPathComponent == "Measurement")
      #expect(environment.startsSync == false)
      #expect(environment.selectsFirstInbox)
      #expect(environment.credentialStore is InMemoryCredentialStore)
      #expect(environment.openedAttachmentsDirectory == nil)
      #expect((environment.tracer as? RecordingTracer) === tracer)
    }

    @Test func aMeasurementOutsideTheSandboxHasNoStore() {
      let environment = MailAppEnvironment.live(
        identifier: "io.maldrakar.mail-app", processEnvironment: [:],
        launch: .measurement(MeasurementLaunch(mode: .launch, storeName: "s")),
        tracer: NoTracer())
      guard case .unavailable = environment.store else {
        Issue.record("a store: \(environment.store)")
        return
      }
      #expect(environment.credentialStore is InMemoryCredentialStore)
    }

    @Test func aUsersLaunchKeepsTheUsersStoreAndSyncs() {
      let environment = MailAppEnvironment.live(
        identifier: "io.maldrakar.mail-app", processEnvironment: Self.sandboxed, launch: .normal,
        tracer: NoTracer())
      #expect(
        environment.store
          == .directory(
            URL.applicationSupportDirectory.appendingPathComponent(
              "io.maldrakar.mail-app", isDirectory: true)))
      #expect(environment.startsSync)
      #expect(environment.selectsFirstInbox == false)
      #expect(!(environment.credentialStore is InMemoryCredentialStore))
      #expect(environment.openedAttachmentsDirectory != nil)
    }

    @Test func aFailedLaunchHasNoStoreAndNoSecrets() {
      let environment = MailAppEnvironment.live(
        identifier: "io.maldrakar.mail-app", processEnvironment: Self.sandboxed,
        launch: .failed("no"), tracer: NoTracer())
      #expect(environment.store == .unavailable(reason: "no"))
      #expect(environment.startsSync == false)
      #expect(environment.credentialStore is InMemoryCredentialStore)
    }
  }
#endif
