// Unit tests for the core reliability state machines: backoff scheduling, hardware encoder self-healing,
// pipeline stall watchdogs, and client decoder backpressure recovery.

import Foundation
#if canImport(TBCore)
@testable import TBCore
#endif

func runReliabilityTests() {
    // 1. BackoffSchedule
    var fast = BackoffSchedule.clientAfterData
    check(fast.nextDelay() == 0.5, "client backoff after data starts fast at 0.5 s")
    check(fast.nextDelay() == 1.0, "second attempt doubles to 1.0 s")
    check(fast.nextDelay() == 2.0, "third attempt doubles to 2.0 s")
    check(fast.nextDelay() == 4.0, "fourth attempt doubles to 4.0 s")
    check(fast.nextDelay() == 8.0, "fifth attempt reaches the 8.0 s cap")
    check(fast.nextDelay() == 8.0, "further attempts stay capped at 8.0 s")
    fast.reset()
    check(fast.nextDelay() == 0.5, "reset returns backoff immediately to the initial delay")

    var refusal = BackoffSchedule.clientAfterRefusal
    let d1 = refusal.nextDelay(), d2 = refusal.nextDelay(), d3 = refusal.nextDelay()
    check(d1 == 1.0 && d2 > d1 && d3 > d2, "refusal backoff grows smoothly")
    for _ in 0..<20 { _ = refusal.nextDelay() }
    check(refusal.nextDelay() == 6.0, "refusal backoff stays capped at 6.0 s")

    var listener = BackoffSchedule.serverListener
    check(listener.nextDelay() == 0.5, "listener recovery starts at 0.5 s")
    for _ in 0..<10 { _ = listener.nextDelay() }
    check(listener.nextDelay() == 15.0, "listener recovery caps at 15.0 s")

    // 2. EncoderHealth
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    var enc = EncoderHealth(maxConsecutiveFailures: 3, maxRecreations: 2, recreationWindow: 60)
    check(enc.recordFailure(status: -1, now: t0) == .keepGoing, "one transient encode failure keeps going")
    check(enc.recordFailure(status: -1, now: t0) == .keepGoing, "two transient encode failures keep going")
    enc.recordSuccess()
    check(enc.consecutiveFailures == 0, "a good frame resets transient failure streak")
    check(enc.recordFailure(status: -1, now: t0) == .keepGoing, "first failure after success keeps going")
    check(enc.recordFailure(status: -1, now: t0) == .keepGoing, "second failure after success keeps going")
    check(enc.recordFailure(status: -1, now: t0) == .recreate, "third consecutive failure triggers encoder recreation")
    // Fatal VideoToolbox status (kVTInvalidSessionErr = -12903) recreates on the very first occurrence
    check(enc.recordFailure(status: -12903, now: t0.addingTimeInterval(5)) == .recreate, "kVTInvalidSessionErr recreates immediately")
    // Third recreation within the 60 s window aborts the session so the client can reconnect cleanly
    check(enc.recordFailure(status: -12911, now: t0.addingTimeInterval(10)) == .abortSession, "exceeding max recreations in window aborts session")
    // Once the window expires, recreation is allowed again
    check(enc.recordStall(now: t0.addingTimeInterval(75)) == .recreate, "encoder stall recreates once recreation window has passed")

    // 3. PipelineWatchdog
    var dog = PipelineWatchdog(encodeTimeout: 3, sendTimeout: 5, heartbeatSendTimeout: 5, clientSilenceTimeout: 8)
    check(dog.check(now: t0) == .healthy, "fresh watchdog is healthy")

    dog.markEncodeStarted(at: t0)
    check(dog.check(now: t0.addingTimeInterval(2.9)) == .healthy, "encode under timeout stays healthy")
    check(dog.check(now: t0.addingTimeInterval(3.0)) == .encoderStalled, "encode stuck at timeout reports encoderStalled")
    dog.markEncodeCompleted(remainingEncoding: 0, at: t0.addingTimeInterval(3.1))
    check(dog.check(now: t0.addingTimeInterval(10)) == .healthy, "completing last encode clears encode timer")

    dog.markSendStarted(at: t0)
    check(dog.check(now: t0.addingTimeInterval(4.9)) == .healthy, "send under timeout stays healthy")
    check(dog.check(now: t0.addingTimeInterval(5.0)) == .socketStalled, "send stuck at timeout reports socketStalled")
    dog.markSendCompleted(remainingSending: 0, at: t0.addingTimeInterval(5.1))
    check(dog.check(now: t0.addingTimeInterval(12)) == .healthy, "completing last send clears send timer")

    dog.markHeartbeatSent(at: t0)
    check(dog.check(now: t0.addingTimeInterval(5.0)) == .socketStalled, "unacknowledged heartbeat detects dead idle socket")
    dog.markHeartbeatAcknowledged()
    check(dog.check(now: t0.addingTimeInterval(20)) == .healthy, "acknowledged heartbeat clears stall")

    // Client liveness check stays disarmed for older clients until a client heartbeat arrives
    dog.markClientActivity(at: t0)
    check(!dog.clientHeartbeatArmed && dog.check(now: t0.addingTimeInterval(60)) == .healthy, "client silence check stays disarmed until first client heartbeat")
    dog.markClientHeartbeat(at: t0)
    check(dog.clientHeartbeatArmed && dog.check(now: t0.addingTimeInterval(7.9)) == .healthy, "armed client heartbeat stays healthy within limit")
    check(dog.check(now: t0.addingTimeInterval(8.0)) == .clientSilent, "silent client past limit triggers clientSilent")
    dog.markClientActivity(at: t0.addingTimeInterval(8.5))
    check(dog.check(now: t0.addingTimeInterval(12.0)) == .healthy, "client traffic refreshes liveness timer")

    // 4. RendererHealth
    var rh = RendererHealth(maxNotReadyFrames: 3)
    check(rh.check(isReadyForMoreMediaData: true, statusFailed: false, requiresFlush: false) == .enqueue, "ready renderer enqueues frame")
    check(rh.check(isReadyForMoreMediaData: false, statusFailed: false, requiresFlush: false) == .dropAndWait, "first not-ready frame drops and waits")
    check(rh.check(isReadyForMoreMediaData: false, statusFailed: false, requiresFlush: false) == .dropAndWait, "second not-ready frame drops and waits")
    check(rh.check(isReadyForMoreMediaData: false, statusFailed: false, requiresFlush: false) == .flushAndRequestKeyframe, "consecutive not-ready frames flush and request keyframe")
    check(rh.consecutiveNotReady == 0, "flush resets not-ready counter")
    check(rh.check(isReadyForMoreMediaData: true, statusFailed: true, requiresFlush: false) == .flushAndRequestKeyframe, "failed renderer status immediately flushes")
    check(rh.check(isReadyForMoreMediaData: true, statusFailed: false, requiresFlush: true) == .flushAndRequestKeyframe, "requiresFlush immediately flushes")

    // 5. DiagnosticsRunner timeout & SIGKILL escalation for processes that ignore SIGTERM
    let hung = DiagnosticsRunner.output(of: "/bin/sh", ["-c", "trap '' TERM; sleep 10"], timeout: 0.2)
    check(hung.isEmpty, "a hung tool that ignores SIGTERM is terminated cleanly within timeout")
}
