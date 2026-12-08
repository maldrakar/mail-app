// Apple-only (0019): without SwiftUI (Linux) this module is empty.
#if canImport(SwiftUI)
  import AppKit
  import Foundation
  import MailAppModel
  import MailContentApple
  import MailCredentials
  import MailCredentialsKeychain
  import MailTrace
  import MailTraceSignpost
  import Synchronization
  import SwiftUI

  /// The app's scene: one window with the accounts, their mailboxes and the messages of the
  /// selected one. Opening it opens the store and starts sync. The app's entry point (in
  /// `App/`) shows it and holds nothing else.
  public struct MailAppScene: Scene {
    @State private var model: AppModel

    /// Creates the scene on `environment`, by default the app's live one.
    ///
    /// The first scene made begins the `launch` interval, which its model ends
    /// (``MailAppModel/AppModel/LaunchEnd``), and starts what the process runs once: the hang
    /// watchdog when `watchesHangs` (the app's Debug builds pass `true`; Release builds for
    /// users do not run it), and the measurement mode when the app was launched with
    /// `-MailMeasure` (``MailAppModel/MeasurementLaunch``), which runs the watchdog in any build.
    public init(environment: MailAppEnvironment = .live(), watchesHangs: Bool = false) {
      // The first model made is the one the scene's state keeps.
      let first = MailAppDelegate.model == nil
      let launch = first ? environment.tracer.begin(.launch) : nil
      let model = AppModel(environment: environment, launch: launch)
      _model = State(initialValue: model)
      Self.removeOnQuit(environment.openedAttachmentsDirectory, of: model)
      if first {
        MailAppDelegate.model = model
        AppInstrumentation.shared.start(with: model, watchesHangs: watchesHangs)
      }
    }

    /// Whether `launch.window` was marked: once, when the first main window's task starts.
    @MainActor private static var markedWindow = false

    /// Marks `launch.window` the first time a main window's task starts.
    @MainActor private static func markWindowOnce(on tracer: any Tracer) {
      guard !markedWindow else { return }
      markedWindow = true
      tracer.event(.launchWindow)
    }

    /// The folders already set to be removed when the app quits.
    @MainActor private static var removedOnQuit: Set<URL> = []

    /// Removes `folder`'s temporary copies of opened attachments when the app quits, even with
    /// no window open: all of them while `model` (the first model made, the one the scene's
    /// state keeps) holds the store's lock, otherwise its own only
    /// (``MailAppModel/AppModel/removeOpenedAttachmentCopies()``). The first start of sync
    /// removes what an earlier run left.
    @MainActor private static func removeOnQuit(_ folder: URL?, of model: AppModel) {
      guard let folder, removedOnQuit.insert(folder).inserted else { return }
      NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification, object: nil, queue: .main
      ) { _ in
        MainActor.assumeIsolated { model.removeOpenedAttachmentCopies() }
      }
    }

    public var body: some Scene {
      // A fixed identifier: without one, the saved window state is keyed by the view's type,
      // and an update that changes the type opens no window at the next launch. It keeps the
      // name it had when the window listed accounts only, so that saved state still matches.
      WindowGroup(id: Self.mainWindowID) {
        MainView(model: model)
          .task {
            Self.markWindowOnce(on: model.tracer)
            await model.open()
          }
          .frame(minWidth: 760, minHeight: 400)
      }
      .defaultSize(width: 1_000, height: 640)
      .commands {
        ComposeCommands(model: model)
        MessageCommands()
      }
      // Compose windows, several at once, each showing one message being written. They are
      // not restored after a relaunch (their drafts are, in each account's Drafts), and add no
      // menu items of their own (File > New Message opens one).
      WindowGroup("New Message", id: Composing.windowID, for: UUID.self) { $id in
        ComposeWindowView(model: model, id: id)
      }
      .defaultSize(width: 640, height: 540)
      .restorationBehavior(.disabled)
      .commandsRemoved()
    }

    /// The main window's identifier.
    static let mainWindowID = "accounts"
  }

  /// The app's delegate (the entry point adopts it): before the app quits, it saves what was
  /// typed in every open compose window, which would otherwise wait for the autosave delay.
  /// When a save fails or takes too long, the app does not quit, and the window concerned says
  /// why (``MailAppModel/AppModel/saveComposersBeforeQuitting()``).
  @MainActor
  public final class MailAppDelegate: NSObject, NSApplicationDelegate {
    /// The scene's model.
    static var model: AppModel?

    override public init() {
      super.init()
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply
    {
      guard let model = Self.model, model.hasOpenComposers else { return .terminateNow }
      Task {
        let mayQuit = await model.saveComposersBeforeQuitting()
        NSApplication.shared.reply(toApplicationShouldTerminate: mayQuit)
      }
      return .terminateLater
    }
  }

  extension MailAppEnvironment {
    /// The app's environment: the store in the Application Support directory of the app's
    /// container (the app is sandboxed, 0019), secrets in the login keychain, servers over IMAP,
    /// the charsets the built-in tables lack decoded by the system (`SystemCharsetDecoder`).
    ///
    /// The data directory is named after the bundle identifier, so it is never the
    /// command-line client's (`mail-app`), even outside the sandbox. A process that is not
    /// sandboxed (a build without entitlements, such as the unsigned CI build) opens no store
    /// at all: its Application Support directory is the user's own, shared with every program.
    /// The sandbox is detected by `APP_SANDBOX_CONTAINER_ID`, which macOS sets in the
    /// environment of every sandboxed app.
    ///
    /// The Keychain items' service is the bundle identifier followed by `.accounts`. The app is
    /// signed ad hoc and has no keychain access group, so it cannot use the data protection
    /// keychain or iCloud Keychain (0012's defaults); its items stay in this Mac's login
    /// keychain, as the command-line client's do.
    ///
    /// Its marks are signposts (`SignpostTracer`, the bundle identifier as their subsystem).
    ///
    /// Launched with `-MailMeasure` (``MailAppModel/MeasurementLaunch``), it is the measurement
    /// mode's environment instead: the store `Application Support/Measurement/<name>` in the
    /// container, never the user's own; no sync, so it connects to nothing; secrets in memory
    /// only (none), so the Keychain is never read; no copies of opened attachments; the first
    /// account's inbox selected as soon as it appears; and a recording of every mark beside the
    /// signposts, which the run reads (``AppInstrumentation``). With measurement switches that
    /// are not valid, no store at all (the app quits).
    public static func live(
      bundle: Bundle = .main,
      processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> MailAppEnvironment {
      let instrumentation = AppInstrumentation.shared
      return live(
        identifier: bundle.bundleIdentifier ?? "", processEnvironment: processEnvironment,
        launch: instrumentation.launch, tracer: instrumentation.tracer)
    }

    /// The app's environment for the bundle identifier `identifier`, launched as `launch`, its
    /// marks going to `tracer`.
    static func live(
      identifier: String, processEnvironment: [String: String],
      launch: AppInstrumentation.Launch, tracer: any Tracer
    ) -> MailAppEnvironment {
      var unavailable: String?
      if identifier.isEmpty {
        unavailable = "the app has no bundle identifier"
      } else if processEnvironment["APP_SANDBOX_CONTAINER_ID", default: ""].isEmpty {
        unavailable =
          "the app is not running sandboxed, so it keeps no data (was it built without its "
          + "entitlements?)"
      }
      var environment: MailAppEnvironment
      switch launch {
      case .failed(let reason):
        // Nothing of the user's: the app quits (AppInstrumentation.start(with:watchesHangs:)).
        environment = MailAppEnvironment(
          store: .unavailable(reason: reason), credentialStore: InMemoryCredentialStore())
        environment.startsSync = false
      case .measurement(let measurement):
        let store: StoreLocation =
          unavailable.map { .unavailable(reason: $0) }
          ?? .directory(measurement.storeDirectory(in: URL.applicationSupportDirectory))
        environment = MailAppEnvironment(store: store, credentialStore: InMemoryCredentialStore())
        environment.startsSync = false
        environment.selectsFirstInbox = true
      case .normal:
        let credentials = KeychainCredentialStore(
          configuration: KeychainConfiguration(
            service: "\(identifier).accounts", synchronizable: false,
            useDataProtectionKeychain: false))
        if let unavailable {
          environment = MailAppEnvironment(
            store: .unavailable(reason: unavailable), credentialStore: credentials)
        } else {
          environment = MailAppEnvironment(
            store: .directory(
              URL.applicationSupportDirectory.appendingPathComponent(identifier, isDirectory: true)
            ),
            credentialStore: credentials)
          // The container's own temporary folder (Data/tmp in the container); `.noindex` keeps
          // the copies out of Spotlight.
          environment.openedAttachmentsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Opened Attachments.noindex", isDirectory: true)
        }
      }
      environment.additionalCharsets = SystemCharsetDecoder()
      environment.tracer = tracer
      return environment
    }
  }

  // MARK: Instrumentation and the measurement mode

  /// What the app runs once per process to be measured: its tracer (signposts; in the
  /// measurement mode a recording beside them), the hang watchdog, and the measurement mode's
  /// run (``MailAppModel/MeasurementLaunch``).
  ///
  /// The measurement mode's run, once the first scene is made: the hang watchdog starts; the
  /// first page of the selected list blocks the main thread once if
  /// `-MailMeasureHangAfterFirstPage` asks for it; at the list's first row the watchdog stops
  /// (on the main actor, here only), and the milestones, the peak memory and the hang counts
  /// are printed as JSON lines on standard output (``MailAppModel/MeasurementLaunch/lines(records:hangs:configuration:peakMemoryBytes:)``);
  /// then the app quits with status 0. A launch that cannot get there (no account, the store
  /// not readable, no first row within ``timeLimit``) quits with status 1, measurement switches
  /// that are not valid with status 2, each saying why on standard error.
  final class AppInstrumentation: Sendable {
    /// How the app was launched.
    enum Launch: Hashable, Sendable {
      /// As any user launches it.
      case normal
      /// In the measurement mode.
      case measurement(MeasurementLaunch)
      /// With measurement switches that cannot be used, for the reason given.
      case failed(String)
    }

    /// The process's, made from its arguments the first time it is used
    /// (`MailAppEnvironment.live`).
    static let shared = AppInstrumentation(
      arguments: CommandLine.arguments,
      subsystem: Bundle.main.bundleIdentifier ?? SignpostTracer.defaultSubsystem)

    /// The watchdog's thresholds: 50 ms between probes, a long wait from 100 ms, a hang from
    /// 250 ms (the owner's, 2026-12-08).
    static let hangThresholds = HangWatchdog<SuspendingClock>.Configuration()
    /// How long the measurement mode waits for the list's first row before it gives up.
    static let timeLimit: Duration = .seconds(120)

    /// How the app was launched.
    let launch: Launch
    /// Where the app marks: signposts, and in the measurement mode the recording too.
    let tracer: any Tracer
    /// Every mark of the measurement mode, its times from the process's start.
    let recording: RecordingTracer?
    private let subsystem: String
    private let signals: AsyncStream<MeasurementSignal>
    private let watchdog = Mutex<HangWatchdog<SuspendingClock>?>(nil)

    /// Reads the measurement switches from `arguments`; marks with `subsystem`.
    init(arguments: [String], subsystem: String) {
      self.subsystem = subsystem
      let signposts = SignpostTracer(subsystem: subsystem)
      let (signals, continuation) = AsyncStream.makeStream(of: MeasurementSignal.self)
      self.signals = signals
      var launch: Launch
      do {
        launch = try MeasurementLaunch.parse(arguments).map(Launch.measurement) ?? .normal
      } catch {
        launch = .failed("the measurement switches cannot be used: \(error)")
      }
      if case .measurement = launch, let sinceStart = Self.timeSinceProcessStart() {
        // The process's start as the origin: the system's start time once, then the monotonic
        // clock, so that a change of the wall clock during the run changes nothing.
        let created = ContinuousClock.now
        let recording = RecordingTracer(now: { sinceStart + (ContinuousClock.now - created) })
        self.recording = recording
        tracer = CombinedTracer(
          signposts, recording, MeasurementSignals(continuation: continuation))
      } else {
        if case .measurement = launch {
          launch = .failed("the process's start time could not be read")
        }
        recording = nil
        tracer = signposts
      }
      self.launch = launch
    }

    /// Starts what this launch runs, once the first scene's `model` is made: the watchdog when
    /// `watchesHangs`, and the measurement mode's run; with measurement switches that cannot be
    /// used, quits.
    @MainActor func start(with model: AppModel, watchesHangs: Bool) {
      switch launch {
      case .normal:
        if watchesHangs { startWatchdog() }
      case .failed(let reason):
        Self.quit(failing: reason, status: 2)
      case .measurement(let measurement):
        startWatchdog()
        Task { await self.run(measurement) }
      }
    }

    private func startWatchdog() {
      // The watchdog's reports go to the unified log too, as durations only.
      let watchdog = HangWatchdog(
        tracer: CombinedTracer(tracer, HangLogTracer(subsystem: subsystem)),
        configuration: Self.hangThresholds)
      self.watchdog.withLock { $0 = watchdog }
      watchdog.start()
    }

    @MainActor private func run(_ measurement: MeasurementLaunch) async {
      let limit = Task {
        do {
          try await Task.sleep(for: Self.timeLimit)
        } catch {
          return
        }
        Self.quit(
          failing: "the list's first row did not appear within \(Self.timeLimit)", status: 1)
      }
      var blocked = false
      waiting: for await signal in signals {
        switch signal {
        case .firstPage:
          guard !blocked, let hang = measurement.hangAfterFirstPage else { continue }
          blocked = true
          Self.blockMainThread(for: hang)
        case .firstRow:
          break waiting
        case .launchEnded(let value):
          switch AppModel.LaunchEnd(rawValue: value) {
          case .sidebarShown: continue
          case .noAccount: Self.quit(failing: "the measurement store has no account", status: 1)
          case .failed, .closed, nil:
            Self.quit(failing: "the measurement store could not be opened or read", status: 1)
          }
        }
      }
      limit.cancel()
      guard measurement.mode == .launch else {
        Self.quit(failing: "the scroll measurement is not built yet", status: 2)
      }
      // The one place that stops it; the probe under way is counted.
      let watchdog = self.watchdog.withLock { $0 }
      await watchdog?.stop()
      let lines = measurement.lines(
        records: recording?.records ?? [], hangs: watchdog?.summary ?? .init(),
        configuration: Self.hangThresholds, peakMemoryBytes: Self.peakMemoryBytes())
      FileHandle.standardOutput.write(Data(lines.map { $0.json + "\n" }.joined().utf8))
      exit(0)
    }

    /// Writes why the measurement failed on standard error, and quits with `status`.
    static func quit(failing reason: String, status: Int32) -> Never {
      FileHandle.standardError.write(Data("MailApp measurement failed: \(reason)\n".utf8))
      exit(status)
    }

    /// Blocks the calling thread (the main one) for `duration`: the injected hang.
    private static func blockMainThread(for duration: Duration) {
      let (seconds, attoseconds) = duration.components
      Thread.sleep(forTimeInterval: Double(seconds) + Double(attoseconds) / 1e18)
    }

    /// How long ago this process started, from the system's record of its start time
    /// (`sysctl` with `KERN_PROC_PID`), or `nil` if it cannot be read.
    static func timeSinceProcessStart() -> Duration? {
      var info = kinfo_proc()
      var size = MemoryLayout<kinfo_proc>.stride
      var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
      guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0,
        size == MemoryLayout<kinfo_proc>.stride
      else { return nil }
      let start = info.kp_proc.p_un.__p_starttime
      var now = timeval()
      gettimeofday(&now, nil)
      let microseconds =
        (Int64(now.tv_sec) - Int64(start.tv_sec)) * 1_000_000 + Int64(now.tv_usec)
        - Int64(start.tv_usec)
      guard start.tv_sec > 0, microseconds >= 0 else { return nil }
      return .microseconds(microseconds)
    }

    /// The process's peak resident size, in bytes.
    static func peakMemoryBytes() -> Int {
      var usage = rusage()
      getrusage(RUSAGE_SELF, &usage)
      return Int(usage.ru_maxrss)
    }
  }

  /// What the measurement mode's run waits for.
  enum MeasurementSignal: Sendable {
    /// A list's page 0 arrived.
    case firstPage
    /// A list's first row appeared.
    case firstRow
    /// The `launch` interval ended, with this value (``MailAppModel/AppModel/LaunchEnd``).
    case launchEnded(Int)
  }

  /// Hands the marks the measurement mode's run waits for to it; marks nothing itself.
  private struct MeasurementSignals: Tracer {
    let continuation: AsyncStream<MeasurementSignal>.Continuation

    func begin(_ point: TracePoint, value: Int) -> TraceInterval {
      TraceInterval(point: point, id: 0)
    }

    func end(_ interval: TraceInterval, value: Int) {
      switch interval.point {
      case .listPage where value == 0: continuation.yield(.firstPage)
      case .launch: continuation.yield(.launchEnded(value))
      default: break
      }
    }

    func event(_ point: TracePoint, value: Int) {
      if point == .listFirstRow { continuation.yield(.firstRow) }
    }
  }
#endif
