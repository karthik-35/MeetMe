// One inference at a time. Invalidation drops stale results without pretending
// to cancel a synchronous C call that is already running.
nonisolated struct TranscriptionGate: Sendable {
    private var generation: UInt64 = 0
    private var busy = false

    var revision: UInt64 { generation }

    mutating func begin() -> UInt64? {
        guard !busy else { return nil }
        busy = true
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
    }

    mutating func finish(_ ticket: UInt64) -> Bool {
        busy = false
        return ticket == generation
    }
}
