// Runs the macOS commands the connection check reads, safely: a command that is missing, fails, hangs or
// never stops cannot freeze the window or flood memory.

import Darwin
import Foundation

enum DiagnosticsRunner {
    static let sizeLimit = 1_000_000

    /// What the command printed (output and errors together). Empty if it could not start or took longer than `timeout`.
    /// A command that prints without end is stopped at `sizeLimit` and what it printed so far is returned.
    static func output(of path: String, _ arguments: [String] = [], timeout: TimeInterval = 10) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let readHandle = pipe.fileHandleForReading

        let lock = NSLock()
        var data = Data()
        var capped = false
        let done = DispatchSemaphore(value: 0)
        readHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            lock.lock(); defer { lock.unlock() }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            data.append(chunk.prefix(sizeLimit - data.count))
            if data.count >= sizeLimit, !capped {
                capped = true
                if process.isRunning { process.terminate() }
            }
        }
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch {
            readHandle.readabilityHandler = nil
            try? readHandle.close()
            try? pipe.fileHandleForWriting.close()
            return ""
        }
        try? pipe.fileHandleForWriting.close()

        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            if process.isRunning {
                process.terminate()
                // Escalate to SIGKILL if a hung macOS tool (such as system_profiler on a wedged bus) ignores SIGTERM.
                if done.wait(timeout: .now() + 0.15) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = done.wait(timeout: .now() + 0.15)
                }
            }
            readHandle.readabilityHandler = nil
            try? readHandle.close()
            lock.lock(); defer { lock.unlock() }
            return capped ? String(decoding: data, as: UTF8.self) : ""
        }
        Thread.sleep(forTimeInterval: 0.05)            // let the last chunk arrive
        readHandle.readabilityHandler = nil
        try? readHandle.close()
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }

    /// The whole check on this Mac: reads the three sources in parallel and builds the report.
    /// `extra` is what the app learned by really trying to connect (or about itself): it goes first, so the top line is the real reason.
    static func run(appVersion: String, protocolVersion: UInt32, extra: (findings: [Finding], outcome: ProbeOutcome?) = ([], nil)) -> String {
        let group = DispatchGroup()
        let lock = NSLock()
        var thunderbolt = "", usb = "", bridge = ""

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let text = output(of: "/usr/sbin/system_profiler", ["SPThunderboltDataType"], timeout: 20)
            lock.lock(); thunderbolt = text; lock.unlock()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let text = output(of: "/usr/sbin/system_profiler", ["SPUSBHostDataType"], timeout: 20)
            lock.lock(); usb = text; lock.unlock()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let text = output(of: "/sbin/ifconfig", ["bridge0"], timeout: 5)
            lock.lock(); bridge = text; lock.unlock()
            group.leave()
        }
        group.wait()

        var cable = Diagnostics.thunderbolt(thunderbolt) + Diagnostics.usb(usb) + Diagnostics.bridge(bridge)
        if let outcome = extra.outcome { cable = ConnectionProbe.reconcile(cable: cable, outcome: outcome) }
        let findings = extra.findings + cable + Diagnostics.advice(cable)
        return Diagnostics.report(findings, appVersion: appVersion, protocolVersion: protocolVersion)
    }
}
