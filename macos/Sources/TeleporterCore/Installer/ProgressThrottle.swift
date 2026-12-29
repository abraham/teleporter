/// Limits how often download progress reaches the UI, regardless of network speed.
struct ProgressThrottle {
    static let interval: Duration = .milliseconds(100)

    private var lastEmission: ContinuousClock.Instant?

    /// Returns `true`, and starts a new interval, when enough time has passed since the last emission.
    mutating func shouldEmit(at now: ContinuousClock.Instant = .now) -> Bool {
        if let lastEmission, now - lastEmission < Self.interval {
            return false
        }
        lastEmission = now
        return true
    }
}
