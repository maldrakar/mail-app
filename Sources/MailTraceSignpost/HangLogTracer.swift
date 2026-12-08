// Apple-only (0017): without the os module (Linux) this file is empty.
#if canImport(os)
  import MailTrace
  import os

  /// Writes the hang watchdog's reports to the Mac's unified log, as the duration only: a line
  /// for each long wait of the main thread (``MailTrace/TracePoint/hang``) and for a hang still
  /// going on (``MailTrace/TracePoint/hangOngoing``), in the given subsystem (the app's bundle
  /// identifier) and the category `hangs`. Every other mark does nothing.
  ///
  /// Meant to be given to the watchdog next to the signposts (``MailTrace/CombinedTracer``). The
  /// lines stay in the Mac's log (`log show --predicate 'subsystem == "io.maldrakar.mail-app"
  /// AND category == "hangs"'`); nothing is sent anywhere.
  public struct HangLogTracer: Tracer {
    /// The category of the lines.
    public static let category = "hangs"

    private let logger: Logger

    /// Creates a tracer that logs to `subsystem`, category ``category``.
    public init(subsystem: String = SignpostTracer.defaultSubsystem) {
      logger = Logger(subsystem: subsystem, category: Self.category)
    }

    public func begin(_ point: TracePoint, value: Int) -> TraceInterval {
      TraceInterval(point: point, id: 0)
    }

    public func end(_ interval: TraceInterval, value: Int) {}

    public func event(_ point: TracePoint, value: Int) {
      // Only an integer reaches the line, written in full (`.public`: it is a duration).
      switch point {
      case .hang:
        logger.notice("The main thread answered after \(value, privacy: .public) ms")
      case .hangOngoing:
        logger.error("The main thread has not answered for \(value, privacy: .public) ms")
      default:
        break
      }
    }
  }
#endif
