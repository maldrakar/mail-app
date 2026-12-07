import Observation
import Testing

/// The harness's own rules.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct HarnessTests {
  @Observable final class Value {
    var count = 0
  }

  /// A wait that never ends fails at its caller after its turns, without a clock.
  @Test func aConditionThatNeverHoldsFailsAtTheCallerAfterItsTurns() async {
    let location = #_sourceLocation
    await withKnownIssue {
      await until(idleTurns: 100, sourceLocation: location) { false }
    } matching: { issue in
      issue.sourceLocation == location
    }
  }

  /// A change of what the condition reads wakes it, and the turns count again from there.
  @Test func aChangeWakesTheWaitAndRestartsItsTurns() async {
    let value = Value()
    let changes = Task { @MainActor in
      for _ in 0..<10 {
        for _ in 0..<20 { await Task.yield() }
        value.count += 1
      }
    }
    // About 200 turns in all, about 20 between two changes.
    await until(idleTurns: 100) { value.count == 10 }
    await changes.value
  }
}
