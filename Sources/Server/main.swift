// tbdisplay-server: run on the MacBook Pro.
// Waits for the iMac client over the Thunderbolt Bridge, then adds a virtual display
// sized to the iMac and streams it as low-latency HEVC, inside a TLS connection
// keyed by the pairing key.

import AppKit
import CoreGraphics
import Network

let usage = """
Usage: tbdisplay-server [options]
  --port N            TCP port (default \(defaultPort))
  --bitrate N         Video bitrate cap in Mbps (default 150). The bitrate falls on a slow link and recovers up to this
  --no-adapt          Keep the bitrate fixed
  --fps N             Frame rate cap (default 60)
  --max-in-flight N   Frames allowed in the encoder or socket at once (default 2)
  --interface NAME    Only accept clients on this interface (default: the Connect over choice in the menu bar item, Thunderbolt at first)
  --any-interface     Accept clients on any interface, including Wi-Fi (not recommended)
  --no-hidpi          Run the iMac at native pixels instead of Retina scaling
  --record DIR        Save a copy of the encoded stream (HEVC, openable in ffmpeg) under DIR, for diagnosing picture faults.
                      The files show your screen. They are owner-only, and recording stops after --record-seconds.
  --record-seconds N  How long to record (default 30)
  --help              Show this help

Pairing: choose "Pair a new Mac..." in the menu bar item, then "Pair with MacBook..." on the iMac, and check both
show the same code. (Copying the pairing-key file to the same place on the iMac also works.) Keyboard and mouse
from the iMac are switched on from the menu bar item.
"""

LogFile.shared = LogFile(url: LogFile.defaultURL(name: "server"))

let args = Arguments(flagNames: ["any-interface", "no-hidpi", "no-adapt", "help"])
if args.flag("help") { print(usage); exit(0) }

var options = ServerOptions()
if let port = args.int("port") { options.port = UInt16(clamping: port) }
if let mbps = args.int("bitrate") { options.bitrate = max(5, mbps) * 1_000_000 }
if let fps = args.int("fps") { options.fps = min(max(fps, 10), 120) }
if let n = args.int("max-in-flight") { options.maxInFlight = min(max(n, 1), 8) }
if let name = args.string("interface") { options.policy = .named(name) }
if args.flag("any-interface") { options.policy = .any }
if args.flag("no-hidpi") { options.hiDPI = false }
if args.flag("no-adapt") { options.adaptBitrate = false }
if let dir = args.string("record") { options.recordDirectory = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath) }
if let seconds = args.int("record-seconds") { options.recordSeconds = Double(min(max(seconds, 1), 600)) }

final class Server {
    private var options: ServerOptions
    let state: ServerState
    private let tracker = FailureTracker()
    private var key: Data
    var pairingKey: Data { key }
    private var listener: NWListener?
    private var session: StreamSession?
    private var pendingLogged = false
    private(set) var gate = ConnectionGate()
    private var pending: [StreamSession] = []      // shaking hands, kept alive until they finish or fail
    private let queue = DispatchQueue(label: "tbdisplay.listener")
    private var listenerBackoff = BackoffSchedule.serverListener
    private var listenerRestartWork: DispatchWorkItem?
    private var listenerReady = false
    private var shuttingDown = false

    init(options: ServerOptions, key: Data, state: ServerState) {
        self.options = options
        self.key = key
        self.state = state
    }

    private func host(of endpoint: NWEndpoint) -> String {
        if case .hostPort(let host, _) = endpoint { return "\(host)".split(separator: "%").first.map(String.init) ?? "\(host)" }
        return "\(endpoint)"
    }

    func start() throws {
        listenerRestartWork?.cancel()
        listenerRestartWork = nil
        guard let port = NWEndpoint.Port(rawValue: options.port) else { throw ProtocolError.badVersion }
        let listener = try NWListener(using: makeTCPParameters(key: key), on: port)
        listener.service = NWListener.Service(name: Host.current().localizedName ?? "MacBook", type: serviceType)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            DispatchQueue.main.async {
                guard self.listener === listener, !self.shuttingDown else { return }
                switch state {
                case .ready:
                    self.listenerReady = true
                    self.listenerBackoff.reset()
                    log("Listening on port \(self.options.port), accepting connections \(self.options.policy.summary). Start tbdisplay-client on the iMac.")
                case .waiting(let error):
                    self.listenerReady = false
                    log("Listener waiting: \(error). Will recover automatically if it stays waiting.")
                    self.scheduleListenerRestart(ifStillWaiting: listener, after: 5)
                case .failed(let error):
                    self.listenerReady = false
                    log("Listener failed: \(error). Restarting automatically.")
                    self.listener?.cancel()
                    self.listener = nil
                    self.scheduleListenerRestart()
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            DispatchQueue.main.async { [self] in
                let address = self.host(of: connection.endpoint)
                if self.tracker.isBlocked(address) {
                    connection.cancel()
                    return
                }
                // Cap the connections still shaking hands, so silent ones cannot use up the server.
                if self.pending.count >= 8 {
                    if !self.pendingLogged { self.pendingLogged = true; log("Too many unauthenticated connections. Refusing new ones until they finish.") }
                    connection.cancel()
                    return
                }
                self.pendingLogged = false
                var sessionOptions = self.options
                if !self.gate.accepts { sessionOptions.pausedNotice = ConnectionGate.pausedNotice }
                let session = StreamSession(connection: connection, options: sessionOptions, state: self.state)
                self.pending.append(session)
                session.onHandshakeFailed = { [weak self] in
                    guard let self else { return }
                    if self.tracker.recordFailure(address) {
                        log("Too many failed attempts from \(address). Refusing it for \(Int(self.tracker.lockout)) seconds.")
                    }
                }
                session.onAuthenticated = { [weak self, weak session] in
                    guard let self, let session else { return }
                    self.pending.removeAll { $0 === session }
                    self.tracker.recordSuccess(address)
                    Prefs.defaults.set(true, forKey: Prefs.everConnected)
                    WakeSender.shared.learn(address: address, interface: interfaceName(of: connection))
                    // One iMac at a time. A client that has proved it holds the key replaces the old one.
                    if let old = self.session, old !== session {
                        log("New client replacing the existing session")
                        old.onClose = nil
                        old.replace()
                    }
                    self.session = session
                }
                session.onClose = { [weak self, weak session] in
                    guard let session else { return }
                    self?.pending.removeAll { $0 === session }
                    if self?.session === session { self?.session = nil }
                }
                session.start()
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    /// Starts listening again with a new key. Everyone paired with the old key is refused.
    /// The old listener gives up its port a moment after cancel, so the new one starts only once it has.
    func restart(key: Data) {
        let old = listener
        listener = nil
        listenerReady = false
        listenerRestartWork?.cancel()
        listenerRestartWork = nil
        pending.forEach { $0.stop() }
        pending = []
        StreamSession.displayHold.drop()
        session?.stop()
        session = nil
        self.key = key
        listenerBackoff.reset()
        guard let old else { startNewListener(); return }
        old.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { DispatchQueue.main.async { self?.startNewListener() } }
        }
        old.cancel()
    }

    private func scheduleListenerRestart(ifStillWaiting target: NWListener? = nil, after explicitDelay: TimeInterval? = nil) {
        guard !shuttingDown else { return }
        listenerRestartWork?.cancel()
        let delay = explicitDelay ?? listenerBackoff.nextDelay()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.shuttingDown else { return }
            if let target {
                guard self.listener === target, !self.listenerReady else { return }
                log("Listener stayed waiting. Restarting it now.")
                self.listener?.cancel()
                self.listener = nil
            }
            self.startNewListener()
        }
        listenerRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Ensures the listener is running after macOS wakes or the Thunderbolt Bridge returns.
    func ensureListenerHealthy(reason: String) {
        guard !shuttingDown else { return }
        guard listener == nil || !listenerReady else { return }
        log("Checking listener after \(reason): restarting.")
        listenerBackoff.reset()
        listener?.cancel()
        listener = nil
        startNewListener()
    }

    /// Releases any active or held virtual display before macOS sleeps, preventing ghost displays after wake.
    func prepareForSleep() {
        pending.forEach { $0.stop() }
        pending = []
        StreamSession.displayHold.drop()
        if let active = session {
            log("Closing active stream before sleep so the virtual display is released cleanly.")
            session = nil
            active.stop()
        }
    }

    private func startNewListener() {
        guard !shuttingDown else { return }
        do { try start() } catch {
            log("Could not start listener: \(error). Retrying automatically.")
            scheduleListenerRestart()
        }
    }

    /// Drops the iMac and refuses it until `resume`, because the client would reconnect within a second.
    func disconnect() {
        gate.pause()
        pending.forEach { $0.stop() }
        pending = []
        session?.end()
        StreamSession.displayHold.drop()
        log("Disconnected from the menu. New connections are refused until you choose Allow connections.")
    }

    func resume() { gate.resume(); log("Connections allowed again.") }

    var policy: InterfacePolicy { options.policy }

    /// The person chose how the iMac reaches this Mac. It is saved, applies to the next connection, and the current
    /// one ends so the iMac meets the new rule (and is told what it is) instead of carrying on the old way.
    func setMode(_ mode: ConnectionMode) {
        mode.save()
        options.policy = .mode(mode)
        log("Connect over: \(mode.title). Connections are accepted \(options.policy.summary).")
        pending.forEach { $0.stop() }
        pending = []
        session?.end()
        StreamSession.displayHold.drop()
    }

    /// Stops everything. `then` runs once the virtual display has really been removed (or after 4 seconds),
    /// because exiting first can leave macOS holding the display for minutes.
    func shutdown(then: @escaping () -> Void = {}) {
        shuttingDown = true
        listenerRestartWork?.cancel()
        listenerRestartWork = nil
        listenerReady = false
        pending.forEach { $0.stop() }
        pending = []
        listener?.cancel()
        listener = nil
        StreamSession.displayHold.drop()
        guard let active = session else { then(); return }
        session = nil
        var finished = false
        let finish = { if !finished { finished = true; then() } }
        active.onClose = finish
        active.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: finish)
    }
}

// Screen Recording permission is required to capture the virtual display.
if !CGPreflightScreenCaptureAccess() {
    log("Screen Recording permission is needed. Approve the prompt, or add Terminal in System Settings > Privacy & Security > Screen & System Audio Recording, then restart Terminal.")
    CGRequestScreenCaptureAccess()
}

let keyAlreadyExisted = PairingKey.exists()
let pairingKey: Data
do {
    pairingKey = try PairingKey.loadOrCreate()
} catch {
    if keyAlreadyExisted {
        log("The pairing key file exists but is not a usable key: \(PairingKey.defaultURL.path). It is 64 hex characters on one line. Fix it, or delete it to make a new key (every paired Mac must then be given the new one). I will not replace it myself.")
    } else {
        log("Could not create the pairing key: \(error)")
    }
    exit(1)
}
log(keyAlreadyExisted ? "Pairing key: \(PairingKey.defaultURL.path)"
                      : "Created a new pairing key at \(PairingKey.defaultURL.path). Pair the iMac with Pair a new Mac… in the menu bar item.")

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let serverState = ServerState()
let server = Server(options: options, key: pairingKey, state: serverState)
PowerLog.onWillSleep = { server.prepareForSleep() }
PowerLog.onDidWake = { server.ensureListenerHealthy(reason: "wake") }
PowerLog.onBridgeCameUp = { server.ensureListenerHealthy(reason: "Thunderbolt Bridge came up") }
PowerLog.start()
WakeSender.shared.state = serverState
WakeSender.shared.start()
let statusController = StatusController(state: serverState, server: server)
UpdateController.shared.checkAtLaunchIfDue()
DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { statusController.showChecklistIfNeeded() }   // once the app has finished starting
do {
    try server.start()
} catch {
    log("Could not start listener: \(error)")
    exit(1)
}

// Ctrl-C removes the virtual display cleanly before exiting.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        log("Stopping")
        server.shutdown { exit(0) }
    }
    source.resume()
    signalSources.append(source)
}

app.run()
