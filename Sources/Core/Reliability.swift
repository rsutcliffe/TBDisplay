// Pure, deterministic reliability state machines shared by the server and client.
// Kept free of sockets, timers and windows so every recovery edge case can be unit tested.

import Foundation

/// Bounded exponential backoff for reconnecting clients and self-healing listeners.
/// Keeps recovery snappy after a working session drops, avoids hammering on repeated refusals,
/// and resets immediately when a link succeeds or the system wakes / interface returns.
struct BackoffSchedule: Equatable {
    let initial: TimeInterval
    let multiplier: Double
    let maximum: TimeInterval
    private(set) var attempt = 0

    init(initial: TimeInterval = 0.5, multiplier: Double = 2.0, maximum: TimeInterval = 8.0) {
        self.initial = max(0.05, initial)
        self.multiplier = max(1.0, multiplier)
        self.maximum = max(self.initial, maximum)
    }

    /// Standard schedule for a client retrying after a healthy stream dropped (fast first retry).
    static var clientAfterData: BackoffSchedule { BackoffSchedule(initial: 0.5, multiplier: 2.0, maximum: 8.0) }

    /// Standard schedule for a client retrying after an immediate refusal or failed handshake.
    /// Capped at 6 s so recovery after a temporary lockout or key fix stays prompt without storming.
    static var clientAfterRefusal: BackoffSchedule { BackoffSchedule(initial: 1.0, multiplier: 1.8, maximum: 6.0) }

    /// Standard schedule for restarting a failed server NWListener.
    static var serverListener: BackoffSchedule { BackoffSchedule(initial: 0.5, multiplier: 2.0, maximum: 15.0) }

    /// Returns the delay for the current attempt and advances the attempt counter.
    mutating func nextDelay() -> TimeInterval {
        let raw = initial * pow(multiplier, Double(attempt))
        let delay = min(maximum, raw)
        if attempt < 30 { attempt += 1 }
        return delay
    }

    /// Resets the schedule so the next failure retries immediately at `initial`.
    mutating func reset() { attempt = 0 }
}

/// Tracks hardware encoder health and decides when to silently recreate a broken VTCompressionSession
/// versus aborting the session so the client can reconnect cleanly.
struct EncoderHealth: Equatable {
    enum Action: Equatable { case keepGoing, recreate, abortSession }

    /// VideoToolbox status codes that indicate the session itself is dead (e.g. after GPU reset or sleep).
    static let fatalStatuses: Set<Int32> = [
        -12903, // kVTInvalidSessionErr
        -12911, // kVTVideoEncoderMalfunctionErr
        -12915, // kVTVideoEncoderNotAvailableNowErr
    ]

    let maxConsecutiveFailures: Int
    let maxRecreations: Int
    let recreationWindow: TimeInterval

    private(set) var consecutiveFailures = 0
    private var recreationTimes: [Date] = []

    init(maxConsecutiveFailures: Int = 3, maxRecreations: Int = 3, recreationWindow: TimeInterval = 60) {
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.maxRecreations = max(1, maxRecreations)
        self.recreationWindow = max(1, recreationWindow)
    }

    /// Records a successful frame encode, clearing transient failure streaks.
    mutating func recordSuccess() {
        consecutiveFailures = 0
    }

    /// Records an encode failure with its VideoToolbox OSStatus (0 when callback returned nil without a status).
    mutating func recordFailure(status: Int32, now: Date = Date()) -> Action {
        consecutiveFailures += 1
        let isFatal = Self.fatalStatuses.contains(status)
        guard isFatal || consecutiveFailures >= maxConsecutiveFailures else {
            return .keepGoing
        }
        return requestRecreation(now: now)
    }

    /// Called when the pipeline watchdog detects an encoder stall (frames stuck in-flight with no callback).
    mutating func recordStall(now: Date = Date()) -> Action {
        requestRecreation(now: now)
    }

    private mutating func requestRecreation(now: Date) -> Action {
        consecutiveFailures = 0
        recreationTimes.removeAll { now.timeIntervalSince($0) > recreationWindow }
        guard recreationTimes.count < maxRecreations else {
            return .abortSession
        }
        recreationTimes.append(now)
        return .recreate
    }
}

/// Detects silent stalls inside a running StreamSession:
/// 1. In-flight encoder or socket callbacks that never complete (wedging `inFlight >= maxInFlight` forever).
/// 2. Heartbeat sends that stall in a dead half-open TCP socket.
/// 3. Optional client-to-server heartbeats (armed only once the client sends at least one, keeping older clients working).
struct PipelineWatchdog: Equatable {
    enum Verdict: Equatable {
        case healthy
        case encoderStalled
        case socketStalled
        case clientSilent
    }

    let encodeTimeout: TimeInterval
    let sendTimeout: TimeInterval
    let heartbeatSendTimeout: TimeInterval
    let clientSilenceTimeout: TimeInterval

    private(set) var oldestEncodeStartedAt: Date?
    private(set) var oldestSendStartedAt: Date?
    private(set) var pendingHeartbeatSince: Date?
    private(set) var clientHeartbeatArmed = false
    private(set) var lastClientActivity: Date?

    init(encodeTimeout: TimeInterval = 3.0,
         sendTimeout: TimeInterval = 5.0,
         heartbeatSendTimeout: TimeInterval = 5.0,
         clientSilenceTimeout: TimeInterval = 8.0) {
        self.encodeTimeout = encodeTimeout
        self.sendTimeout = sendTimeout
        self.heartbeatSendTimeout = heartbeatSendTimeout
        self.clientSilenceTimeout = clientSilenceTimeout
    }

    mutating func markEncodeStarted(at now: Date) {
        if oldestEncodeStartedAt == nil { oldestEncodeStartedAt = now }
    }

    mutating func markEncodeCompleted(remainingEncoding: Int, at now: Date) {
        oldestEncodeStartedAt = remainingEncoding > 0 ? now : nil
    }

    mutating func markSendStarted(at now: Date) {
        if oldestSendStartedAt == nil { oldestSendStartedAt = now }
    }

    mutating func markSendCompleted(remainingSending: Int, at now: Date) {
        oldestSendStartedAt = remainingSending > 0 ? now : nil
    }

    mutating func markHeartbeatSent(at now: Date) {
        if pendingHeartbeatSince == nil { pendingHeartbeatSince = now }
    }

    mutating func markHeartbeatAcknowledged() {
        pendingHeartbeatSince = nil
    }

    /// Arms client liveness checking the first time a client sends a heartbeat (or refreshes on any client traffic once armed).
    mutating func markClientHeartbeat(at now: Date) {
        clientHeartbeatArmed = true
        lastClientActivity = now
    }

    mutating func markClientActivity(at now: Date) {
        if clientHeartbeatArmed { lastClientActivity = now }
    }

    /// Clears encoder/send timestamps after an encoder recreation so recovery gets a fresh window.
    mutating func resetMediaTimers() {
        oldestEncodeStartedAt = nil
        oldestSendStartedAt = nil
    }

    func check(now: Date) -> Verdict {
        if let encodeSince = oldestEncodeStartedAt, now.timeIntervalSince(encodeSince) >= encodeTimeout {
            return .encoderStalled
        }
        if let sendSince = oldestSendStartedAt, now.timeIntervalSince(sendSince) >= sendTimeout {
            return .socketStalled
        }
        if let hbSince = pendingHeartbeatSince, now.timeIntervalSince(hbSince) >= heartbeatSendTimeout {
            return .socketStalled
        }
        if clientHeartbeatArmed, let last = lastClientActivity, now.timeIntervalSince(last) >= clientSilenceTimeout {
            return .clientSilent
        }
        return .healthy
    }
}

/// Guards the client's AVSampleBufferVideoRenderer against backpressure stalls or silent decode wedging.
struct RendererHealth: Equatable {
    enum Action: Equatable { case enqueue, dropAndWait, flushAndRequestKeyframe }

    let maxNotReadyFrames: Int
    private(set) var consecutiveNotReady = 0

    init(maxNotReadyFrames: Int = 5) {
        self.maxNotReadyFrames = max(1, maxNotReadyFrames)
    }

    mutating func check(isReadyForMoreMediaData: Bool, statusFailed: Bool, requiresFlush: Bool) -> Action {
        if statusFailed || requiresFlush {
            consecutiveNotReady = 0
            return .flushAndRequestKeyframe
        }
        if isReadyForMoreMediaData {
            consecutiveNotReady = 0
            return .enqueue
        }
        consecutiveNotReady += 1
        if consecutiveNotReady >= maxNotReadyFrames {
            consecutiveNotReady = 0
            return .flushAndRequestKeyframe
        }
        return .dropAndWait
    }

    mutating func reset() {
        consecutiveNotReady = 0
    }
}
