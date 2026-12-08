// Apple-only (0017): without the os module (Linux) this module is empty.
#if canImport(os)
  import MailTrace
  import os

  /// The tracer of the app: every mark is a signpost, for a tool such as Instruments to record.
  ///
  /// The signposts go to a log of the given subsystem with the `.dynamicTracing` category, not
  /// the Points of Interest category (`.pointsOfInterest`); whether, and in which instrument, a
  /// recording shows them is still to be verified. The system turns such a log on only while a
  /// tool records it; otherwise a mark costs a check of that state (see
  /// `SignpostCostMeasurementTests`). Signposts stay in the Mac's signpost buffers: nothing is
  /// sent anywhere. A mark carries its point's name and its one integer, never a string.
  public struct SignpostTracer: Tracer {
    /// The app's bundle identifier, the subsystem by default.
    public static let defaultSubsystem = "io.maldrakar.mail-app"

    private let signposter: OSSignposter

    /// Creates a tracer whose signposts belong to `subsystem`.
    public init(subsystem: String = SignpostTracer.defaultSubsystem) {
      signposter = OSSignposter(logHandle: OSLog(subsystem: subsystem, category: .dynamicTracing))
    }

    /// Whether a tool is recording this tracer's signposts now.
    public var isRecording: Bool { signposter.isEnabled }

    /// Begins a signpost interval. While nobody records, it does nothing more than check that,
    /// and the interval's identifier is 0 (`OSSignpostID.null`); its end then does nothing, so an
    /// interval that began before a recording started is not in that recording.
    public func begin(_ point: TracePoint, value: Int) -> TraceInterval {
      guard signposter.isEnabled else { return TraceInterval(point: point, id: 0) }
      let id = signposter.makeSignpostID()
      // The state is made again from the identifier at the end, so that the interval stays a
      // portable value.
      _ = signposter.beginInterval(Self.name(of: point), id: id, "\(value)")
      return TraceInterval(point: point, id: id.rawValue)
    }

    public func end(_ interval: TraceInterval, value: Int) {
      guard interval.id != OSSignpostID.null.rawValue else { return }
      signposter.endInterval(
        Self.name(of: interval.point), .beginState(id: OSSignpostID(interval.id)), "\(value)")
    }

    public func event(_ point: TracePoint, value: Int) {
      signposter.emitEvent(Self.name(of: point), "\(value)")
    }

    /// The signpost name of `point`: its ``MailTrace/TracePoint/name``, as the static string
    /// os_signpost needs.
    static func name(of point: TracePoint) -> StaticString {
      switch point {
      case .launch: "launch"
      case .launchWindow: "launch.window"
      case .storeOpen: "store.open"
      case .accountsRead: "accounts.read"
      case .sidebarShown: "sidebar.shown"
      case .listPage: "list.page"
      case .listDecode: "list.decode"
      case .listUpdate: "list.update"
      case .listRebuild: "list.rebuild"
      case .listFirstRow: "list.first_row"
      case .rulesCompile: "rules.compile"
      case .messageOpen: "message.open"
      case .messageRead: "message.read"
      case .bodyFetch: "body.fetch"
      case .messageParse: "message.parse"
      case .htmlSanitize: "html.sanitize"
      case .documentBuild: "document.build"
      case .webviewLoad: "webview.load"
      case .syncPass: "sync.pass"
      case .syncMailbox: "sync.mailbox"
      case .hang: "hang"
      case .hangOngoing: "hang.ongoing"
      }
    }
  }
#endif
