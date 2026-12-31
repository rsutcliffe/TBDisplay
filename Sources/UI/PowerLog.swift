// Writes sleeping, waking and Thunderbolt Bridge changes into the log, each with a time, so the next time the cable
// link fails to come back the log shows what happened first, and notifies the app so it can recover immediately
// instead of waiting for stale timers. The wording and change detection are LinkWatch.

import AppKit
import Darwin

enum PowerLog {
    private static var watch = LinkWatch()          // touched on the main thread only
    private static var timer: DispatchSourceTimer?
    private static var lastBridgeUp: Bool?

    /// Reactive hooks called on the main thread so the server and client can heal immediately on sleep/wake or link return.
    static var onWillSleep: (() -> Void)?
    static var onDidWake: (() -> Void)?
    static var onBridgeCameUp: (() -> Void)?
    static var onBridgeWentDown: (() -> Void)?

    /// Fast in-process bridge state read via getifaddrs (microseconds, never blocks on a subprocess).
    /// Returns nil when bridge0 does not exist at all, true when it has an IPv4 address (link active), false otherwise.
    static func bridgeStatus() -> Bool? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var exists = false
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            if String(cString: entry.ifa_name) == defaultInterfaceName {
                exists = true
                if let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) {
                    return true
                }
            }
            cursor = entry.ifa_next
        }
        return exists ? false : nil
    }

    /// The bridge is up when it has an IPv4 address (macOS gives it one only while the cable link is active).
    /// NWPathMonitor does not list bridge0 as an available interface even when it works, so it is read directly.
    static func bridgeIsUp() -> Bool {
        bridgeStatus() == true
    }

    private static func pollBridge() {
        let up = bridgeIsUp()
        if let line = watch.update(bridgeUp: up) { log(line) }
        let previous = lastBridgeUp
        lastBridgeUp = up
        if previous == false && up {
            onBridgeCameUp?()
        } else if previous == true && !up {
            onBridgeWentDown?()
        }
    }

    static func start() {
        let center = NSWorkspace.shared.notificationCenter
        let events: [(Notification.Name, PowerEvent)] = [
            (NSWorkspace.willSleepNotification, .willSleep), (NSWorkspace.didWakeNotification, .didWake),
            (NSWorkspace.screensDidSleepNotification, .displaysSlept), (NSWorkspace.screensDidWakeNotification, .displaysWoke),
        ]
        for (name, event) in events {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                log(event.text)
                switch event {
                case .willSleep:
                    onWillSleep?()
                case .didWake:
                    let up = bridgeIsUp()
                    log("Thunderbolt Bridge after waking: \(up ? "up" : "down").")
                    pollBridge()
                    onDidWake?()
                default:
                    break
                }
            }
        }
        pollBridge()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { pollBridge() }
        timer.resume()
        self.timer = timer
    }
}
