import Foundation
import Testing
@testable import Tavo

@MainActor
struct VariableSaveQueueTests {
    @Test func writesRunInOrderAndDoneWaitsForThem() async {
        let queue = VariableSaveQueue()
        var values: [String] = []
        queue.enqueue {
            try? await Task.sleep(for: .milliseconds(20))
            values.append("name")
            return true
        }
        queue.enqueue { values.append("value"); return true }
        #expect(await queue.waitForWrites())
        #expect(values == ["name", "value"])
    }

    @Test func failureStopsPendingWritesAndAllowsRetry() async {
        let queue = VariableSaveQueue()
        var skipped = false
        queue.enqueue { false }
        queue.enqueue(onSkip: { skipped = true }) { Issue.record("A failed save must stop queued writes"); return true }
        #expect(!(await queue.waitForWrites()))
        #expect(skipped)
        queue.enqueue { true }
        #expect(await queue.waitForWrites())
    }
}
