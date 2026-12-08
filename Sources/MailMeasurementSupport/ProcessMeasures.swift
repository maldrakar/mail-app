#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// The process's peak resident size: a high-water mark, so it shows where memory grew, never
/// that it shrank.
public enum PeakMemory {
  public static var residentMegabytes: Double { Double(residentBytes()) / 1_048_576 }

  public static func residentBytes() -> Int {
    var usage = rusage()
    #if canImport(Darwin)
      getrusage(RUSAGE_SELF, &usage)
      return Int(usage.ru_maxrss)
    #else
      // Glibc imports RUSAGE_SELF as an enum value; getrusage takes its raw value.
      getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
      return Int(usage.ru_maxrss) * 1_024
    #endif
  }
}

/// The processor time of the whole process (user and system, all threads) over some writes,
/// with half a second's pause before and after them, so that the work of earlier writes is
/// done before it starts and the work the writes leave (fetches of observations whose values
/// did not change what the waits look at) is in it.
public struct ProcessorTime {
  public static let pause: Duration = .milliseconds(500)
  private var start: Double

  public static func start() async throws -> ProcessorTime {
    try await Task.sleep(for: pause)
    return ProcessorTime(start: seconds)
  }

  /// Milliseconds of processor time per write, for `count` writes.
  public func end(per count: Int) async throws -> Double {
    try await Task.sleep(for: Self.pause)
    return (Self.seconds - start) * 1_000 / Double(count)
  }

  public static var seconds: Double {
    var usage = rusage()
    #if canImport(Darwin)
      getrusage(RUSAGE_SELF, &usage)
    #else
      getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
    #endif
    func value(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
    return value(usage.ru_utime) + value(usage.ru_stime)
  }
}

/// The processor time of the main thread, which runs the main actor, from ``start()`` on: how
/// long the main actor was busy (whatever ran on it, the measurement's own waiting included).
/// Read on the main actor, so on the main thread.
@MainActor
public struct MainThreadTime {
  private var start: Double

  public static func start() -> MainThreadTime {
    MainThreadTime(start: seconds)
  }

  /// Milliseconds of the main thread's processor time per write, for `count` writes.
  public func end(per count: Int) -> Double {
    (Self.seconds - start) * 1_000 / Double(count)
  }

  public static var seconds: Double {
    #if canImport(Darwin)
      Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9
    #else
      var time = timespec()
      clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
      return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    #endif
  }
}
