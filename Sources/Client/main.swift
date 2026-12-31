// tbdisplay-client: run on the iMac.
// Finds the MacBook over the Thunderbolt Bridge, tells it the iMac's screen size,
// then decodes and shows the HEVC stream full screen with no buffering.
// Press Esc or Q on the iMac keyboard to quit.

import AppKit
import AVFoundation
import CoreMedia
import IOKit.pwr_mgt
import Network

let usage = """
Usage: tbdisplay-client [options]
  --host ADDRESS      Connect to this address instead of finding the MacBook automatically
  --port N            TCP port (default \(defaultPort))
  --interface NAME    Only use this network interface (default \(defaultInterfaceName))
  --any-interface     Allow any interface, including Wi-Fi (not recommended)
  --windowed          Show in a normal window for testing
  --screen N          Which iMac screen to use (default 0, the main screen)
  (Paired with two Macs? Control-Option-Command-M shows the other one.)
  --input             Send this Mac's keyboard and mouse to the MacBook (the MacBook must allow it in its menu bar item).
                      Esc and Q then go to the MacBook. Quit with Control-Option-Command-Q.

Pairing: press "Pair with MacBook..." in this window and "Pair a new Mac..." on the MacBook, and check both show
the same code. (Copying pairing-key from the MacBook into ~/Library/Application Support/tbdisplay/ also works.)
  --check             Print the connection check (what the Check connection button shows) and exit
  --help              Show this help
"""

LogFile.shared = LogFile(url: LogFile.defaultURL(name: "client"))

let args = Arguments(flagNames: ["any-interface", "windowed", "input", "check", "help"])
if args.flag("help") { print(usage); exit(0) }

struct ClientOptions {
    var host: String?
    var port: UInt16 = defaultPort
    var policy: InterfacePolicy = .mode(ConnectionMode.saved())
    var windowed = false
    var screenIndex = 0
    var input = false
}

var options = ClientOptions()
options.host = args.string("host")
if let port = args.int("port") { options.port = UInt16(clamping: port) }
if let name = args.string("interface") { options.policy = .named(name) }
if args.flag("any-interface") { options.policy = .any }
options.windowed = args.flag("windowed")
if let screen = args.int("screen") { options.screenIndex = screen }
options.input = args.flag("input") || Prefs.defaults.bool(forKey: Prefs.sendInput)

// --check: the same check as the Check connection button, printed here, for support and for the tests
if args.flag("check") {
    print(DiagnosticsRunner.run(appVersion: appVersion, protocolVersion: protocolVersion, extra: MacBookProbe.run(policy: options.policy)))
    exit(0)
}

// MARK: - Window and video view

final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class VideoView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private let cursorLayer = CALayer()      // the MacBook's pointer, drawn here so it never waits for a video frame
    private var cursorPosition: CursorPosition?
    private let statusLabel = NSTextField(labelWithString: "")
    var onQuit: (() -> Void)?
    var onInput: ((InputEvent) -> Void)? { didSet { updateTrackingAreas() } }   // set only while input is sent
    var onSwitchMac: (() -> Void)?         // Control-Option-Command-M: show the other Mac

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
        cursorLayer.isHidden = true
        layer?.addSublayer(cursorLayer)

        statusLabel.textColor = NSColor(white: 0.6, alpha: 1)
        statusLabel.font = .systemFont(ofSize: 22, weight: .medium)
        statusLabel.alignment = .center
        statusLabel.maximumNumberOfLines = 0
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        displayLayer.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
        placeCursor()
    }

    /// The iMac's own pointer is invisible over the picture; the MacBook's is drawn there instead. macOS applies
    /// this again whenever the pointer comes over the view, which the one-off hide in `present` does not.
    private static let noCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
    override func resetCursorRects() { addCursorRect(bounds, cursor: Self.noCursor) }

    // MARK: Pointer from the MacBook (main thread)

    func setCursorShape(_ shape: CursorShape) {
        guard let image = NSImage(data: shape.png), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let scale = CGFloat(shape.scale)
        let size = CGSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.contents = cg
        cursorLayer.contentsScale = scale
        cursorLayer.bounds = CGRect(origin: .zero, size: size)
        // The hotspot is measured from the top left of the image, and layer anchors from the bottom left.
        cursorLayer.anchorPoint = CGPoint(x: CGFloat(shape.hotspotX) / 100 / size.width,
                                          y: 1 - CGFloat(shape.hotspotY) / 100 / size.height)
        CATransaction.commit()
        placeCursor()
    }

    func setCursorPosition(_ position: CursorPosition?) {
        cursorPosition = position
        placeCursor()
    }

    private func placeCursor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let p = cursorPosition, p.visible, cursorLayer.contents != nil {
            cursorLayer.position = CGPoint(x: CGFloat(p.x) / 1_000_000 * bounds.width,
                                           y: bounds.height - CGFloat(p.y) / 1_000_000 * bounds.height)
            cursorLayer.isHidden = false
        } else {
            cursorLayer.isHidden = true
        }
        CATransaction.commit()
    }

    // MARK: Keyboard and mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        if onInput != nil {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }
    }

    override func keyDown(with event: NSEvent) {
        let chord: NSEvent.ModifierFlags = [.control, .option, .command]
        if event.modifierFlags.isSuperset(of: chord), event.charactersIgnoringModifiers?.lowercased() == "m" {
            onSwitchMac?()
        } else if onInput != nil {
            if event.modifierFlags.isSuperset(of: chord), event.charactersIgnoringModifiers?.lowercased() == "q" {
                onQuit?()
            } else {
                forward(.keyDown, event)
            }
        } else if event.keyCode == 53 || event.charactersIgnoringModifiers?.lowercased() == "q" {
            onQuit?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) { onInput != nil ? forward(.keyUp, event) : super.keyUp(with: event) }

    override func flagsChanged(with event: NSEvent) {
        guard onInput != nil else { return super.flagsChanged(with: event) }
        // A modifier key arrives as a flags change. Work out whether it went down or up.
        let masks: [UInt16: NSEvent.ModifierFlags] = [54: .command, 55: .command, 56: .shift, 60: .shift,
                                                      58: .option, 61: .option, 59: .control, 62: .control,
                                                      57: .capsLock, 63: .function]
        guard let mask = masks[event.keyCode] else { return }
        forward(event.modifierFlags.contains(mask) ? .keyDown : .keyUp, event)
    }

    override func mouseMoved(with event: NSEvent) { onInput != nil ? forward(.mouseMove, event) : super.mouseMoved(with: event) }
    override func mouseDragged(with event: NSEvent) { onInput != nil ? forward(.mouseMove, event) : super.mouseDragged(with: event) }
    override func rightMouseDragged(with event: NSEvent) { onInput != nil ? forward(.mouseMove, event) : super.rightMouseDragged(with: event) }
    override func otherMouseDragged(with event: NSEvent) { onInput != nil ? forward(.mouseMove, event) : super.otherMouseDragged(with: event) }
    override func mouseDown(with event: NSEvent) { onInput != nil ? forward(.mouseDown, event, button: 0) : super.mouseDown(with: event) }
    override func mouseUp(with event: NSEvent) { onInput != nil ? forward(.mouseUp, event, button: 0) : super.mouseUp(with: event) }
    override func rightMouseDown(with event: NSEvent) { onInput != nil ? forward(.mouseDown, event, button: 1) : super.rightMouseDown(with: event) }
    override func rightMouseUp(with event: NSEvent) { onInput != nil ? forward(.mouseUp, event, button: 1) : super.rightMouseUp(with: event) }
    override func otherMouseDown(with event: NSEvent) { onInput != nil ? forward(.mouseDown, event, button: 2) : super.otherMouseDown(with: event) }
    override func otherMouseUp(with event: NSEvent) { onInput != nil ? forward(.mouseUp, event, button: 2) : super.otherMouseUp(with: event) }

    override func scrollWheel(with event: NSEvent) {
        guard onInput != nil else { return super.scrollWheel(with: event) }
        // Trackpads report pixels. A mouse wheel reports lines, so treat a line as 10 pixels.
        let unit: CGFloat = event.hasPreciseScrollingDeltas ? 100 : 1000
        forward(.scroll, event, scrollX: Int32(event.scrollingDeltaX * unit), scrollY: Int32(event.scrollingDeltaY * unit))
    }

    private func forward(_ kind: InputEvent.Kind, _ event: NSEvent, button: UInt8 = 0, scrollX: Int32 = 0, scrollY: Int32 = 0) {
        var e = InputEvent(kind: kind)
        if kind == .mouseMove {
            // Relative movement as a share of this screen, so the MacBook decides where the pointer goes.
            e.dx = Int32(max(-2_000_000, min(2_000_000, event.deltaX / max(bounds.width, 1) * 1_000_000)))
            e.dy = Int32(max(-2_000_000, min(2_000_000, event.deltaY / max(bounds.height, 1) * 1_000_000)))
        }
        e.button = button; e.scrollX = scrollX; e.scrollY = scrollY
        if kind == .keyDown || kind == .keyUp { e.keyCode = UInt32(event.keyCode) }
        e.flags = UInt32(truncatingIfNeeded: event.modifierFlags.rawValue)
        onInput?(e)
    }

    func setStatus(_ text: String?) {
        statusLabel.stringValue = text ?? ""
        statusLabel.isHidden = (text == nil)
    }
}

// MARK: - Client

final class Client {
    private var options: ClientOptions
    private let hello: Hello
    private let view: VideoView
    private let renderer: AVSampleBufferVideoRenderer
    private let queue = DispatchQueue(label: "tbdisplay.client", qos: .userInteractive)
    var onModel: ((ClientModel) -> Void)?      // called on the main thread whenever the model changes
    var onMacs: (([String], String?) -> Void)? // main thread: the Macs known by name, and the one shown or chosen

    // State on `queue`
    private var model = ClientModel()
    private static let connectTimeout: TimeInterval = 8
    // After Disconnect the client asks the MacBook every so often whether it is allowing connections again.
    // TBDISPLAY_ENDED_POLL_SECONDS lets the tests shorten it.
    private static let endedPollSeconds: TimeInterval = ProcessInfo.processInfo.environment["TBDISPLAY_ENDED_POLL_SECONDS"].flatMap(TimeInterval.init) ?? 30
    private var endedPollStartedAt = Date()
    private var endedPolling = false
    private var browseStartedAt = Date()     // when the current search for the MacBook began
    private var ended = false              // the MacBook said Disconnect: no retrying until the person presses Reconnect
    private var stopped = false
    private var connection: NWConnection?
    private var reconnectWork: DispatchWorkItem?
    private var reconnectBackoff = BackoffSchedule.clientAfterRefusal
    private var rendererHealth = RendererHealth()
    private var decodeFailureObserver: NSObjectProtocol?
    private var clientHeartbeatTimer: DispatchSourceTimer?
    private var key = Data()
    private var browser: NWBrowser?
    private var found: [String: (result: NWBrowser.Result, interface: NWInterface?)] = [:]   // Macs the current search has found, by name
    private var knownMacs = Set<String>()  // every Mac seen since the client started
    private var currentMac: String?        // the Mac this connection is to (nil with --host)
    private var currentKey: Data?          // the key that connection uses
    private var avoidMac: String?          // the Mac whose last attempt was refused: another gets its turn
    private var waitingForOtherMac = false // the Mac wanted has not appeared yet, and another is about to be shown instead
    private var format: CMVideoFormatDescription?
    private var awaitingKeyframe = true
    private var lastKeyframeRequest = Date.distantPast
    private var lastMessage = Date()
    private var gotServerData = false      // heartbeat or video seen on this connection
    private var lastProgress = Date()      // when the MacBook last sent anything, or when the client started
    private var stallReported = false
    private var shownPicture = false
    private var mouseCaptured = false
    private var cursorLogged = false       // the first pointer message of a connection is logged once
    private var watchdog: DispatchSourceTimer?
    private var statFrames = 0
    private var statBytes = 0
    private var statsTimer: DispatchSourceTimer?

    init(options: ClientOptions, screen: NSScreen, view: VideoView) {
        self.options = options
        self.view = view
        self.renderer = view.displayLayer.sampleBufferRenderer
        let scale = screen.backingScaleFactor
        // Report the panel's native pixels, not the current scaled mode, so the stream stays sharp.
        var pixelW = Int(screen.frame.width * scale), pixelH = Int(screen.frame.height * scale)
        if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
           let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode],
           let native = modes.first(where: { $0.ioFlags & 0x02000000 != 0 }) {   // kDisplayModeNativeFlag
            pixelW = native.pixelWidth
            pixelH = native.pixelHeight
        }
        self.hello = Hello(version: protocolVersion,
                           pixelWidth: UInt32(pixelW),
                           pixelHeight: UInt32(pixelH),
                           scale: UInt32(scale.rounded()),
                           refreshRate: UInt32(max(screen.maximumFramesPerSecond, 60)),
                           appVersion: appVersion)
    }

    func start() {
        decodeFailureObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferDisplayLayerFailedToDecode, object: view.displayLayer, queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                guard let self, !self.stopped, self.connection != nil else { return }
                log("Decoder reported a frame decode failure. Flushing and requesting a fresh keyframe.")
                self.renderer.flush()
                self.rendererHealth.reset()
                self.awaitingKeyframe = true
                self.requestKeyframe(force: true)
            }
        }

        let heartbeat = DispatchSource.makeTimerSource(queue: queue)
        heartbeat.schedule(deadline: .now() + 2, repeating: 2)
        heartbeat.setEventHandler { [weak self] in
            guard let self, !self.stopped, self.gotServerData, let conn = self.connection else { return }
            conn.send(content: frameMessage(.heartbeat, Data()), completion: .idempotent)
        }
        heartbeat.resume()
        clientHeartbeatTimer = heartbeat
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, self.connection != nil, self.statFrames > 0 else { return }
            log(String(format: "%.1f fps received, %.1f Mbps", Double(self.statFrames) / 5,
                       Double(self.statBytes) * 8 / 5 / 1_000_000))
            self.statFrames = 0; self.statBytes = 0
        }
        timer.resume()
        statsTimer = timer

        // The server sends a heartbeat every second. Silence for 4 seconds means the link is dead,
        // which an idle screen alone would never show.
        let dog = DispatchSource.makeTimerSource(queue: queue)
        dog.schedule(deadline: .now() + 1, repeating: 1)
        dog.setEventHandler { [weak self] in
            guard let self else { return }
            // Fifteen seconds with nothing from the MacBook: the window starts giving advice about the cable.
            if !self.stallReported, Date().timeIntervalSince(self.lastProgress) > 15,
               self.model.phase != .streaming, self.model.phase != .waitingForPicture {
                self.stallReported = true
                self.event(.stalled)
            }
            // A search that has found nothing for a while is started afresh: after a cable link returns, Bonjour can
            // stay silent about the Thunderbolt Bridge until the client is restarted.
            if self.ended, !self.endedPolling, self.connection == nil,
               BrowseRefresh.due(startedAt: self.endedPollStartedAt, now: Date(), interval: Client.endedPollSeconds) {
                self.endedPolling = true
                let policy = self.options.policy
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let result = MacBookProbe.run(policy: policy)
                    self?.queue.async {
                        guard let self else { return }
                        self.endedPolling = false
                        self.endedPollStartedAt = Date()
                        if self.ended, ConnectionProbe.canReconnect(result.outcome) {
                            log("The MacBook is allowing connections again. Reconnecting.")
                            self.reconnect()
                        }
                    }
                }
            }
            if self.connection == nil, self.browser != nil, !self.ended,
               BrowseRefresh.due(startedAt: self.browseStartedAt, now: Date()) {
                self.browse()
            }
            guard let active = self.connection,
                  Watchdog.shouldDrop(armed: self.gotServerData, lastMessage: self.lastMessage, now: Date(), limit: 4) else { return }
            log("No data from the MacBook for 4 seconds")
            self.disconnected(nil, from: active, lost: true)
        }
        dog.resume()
        watchdog = dog

        queue.async { self.publishMacs(); self.connect() }
    }

    /// The checkbox in the setup window. It applies from the next picture, without a restart.
    func setInput(_ on: Bool) {
        queue.async { [weak self] in
            self?.options.input = on
            if !on { self?.captureMouse(false) }
        }
    }

    /// With --input the iMac pointer is detached from the screen while connected, so its movement
    /// goes to the MacBook and can run past the edge of this display. It is released when the link drops.
    private func captureMouse(_ on: Bool) {
        let on = on && options.input
        guard on != mouseCaptured else { return }
        mouseCaptured = on
        DispatchQueue.main.async { _ = CGAssociateMouseAndMouseCursorPosition(on ? 0 : 1) }
    }

    func sendInput(_ event: InputEvent) {
        queue.async { [weak self] in
            self?.connection?.send(content: frameMessage(.input, event.encode()), completion: .idempotent)
        }
    }

    /// Feeds an event to the model and tells the window what to show.
    private func event(_ e: ClientEvent) {
        model.handle(e)
        let snapshot = model
        DispatchQueue.main.async { self.onModel?(snapshot) }
    }

    // MARK: Connecting (on queue)

    private func scheduleReconnect(after delay: TimeInterval) {
        reconnectWork?.cancel()
        guard !stopped, !ended else { reconnectWork = nil; return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped, !self.ended, self.connection == nil else { return }
            self.reconnectWork = nil
            self.connect()
        }
        reconnectWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func connect() {
        guard !stopped, !ended, connection == nil else { return }
        reconnectWork?.cancel()
        reconnectWork = nil
        // The pairing key is read each time, so copying it in while the client waits is enough.
        guard let loaded = PairingKey.load(forMac: nil) else {
            log("No pairing key in \(PairingKey.defaultURL.deletingLastPathComponent().path). Press Pair with MacBook... to pair.")
            event(.keyMissing)
            scheduleReconnect(after: 2)
            return
        }
        key = loaded
        event(.keyFound)
        if let host = options.host {
            let params = makeTCPParameters(key: key)
            if case .named(let name) = options.policy {
                if let iface = findInterface(named: name) {
                    params.requiredInterface = iface
                } else {
                    log("Interface \(name) not found. Connecting to \(host) by normal routing.")
                }
            }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host),
                                               port: NWEndpoint.Port(rawValue: options.port) ?? 47800)
            currentMac = nil
            currentKey = loaded
            open(endpoint, params: params)
        } else {
            browse()
        }
    }

    private func browse() {
        browser?.cancel()
        browseStartedAt = Date()
        log("Looking for the MacBook \(options.policy.summary)")

        found = [:]
        currentMac = nil
        waitingForOtherMac = false
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: makeTCPParameters(key: key))
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.connection == nil, self.browser === browser else { return }
            let policy = self.options.policy
            var found: [String: (result: NWBrowser.Result, interface: NWInterface?)] = [:]
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint else { continue }
                if case .any = policy {
                    found[name] = (result, nil)
                } else if let iface = result.interfaces.first(where: { policy.allows(interfaceName: $0.name, kind: interfaceKind($0.type)) }) {
                    found[name] = (result, iface)
                }
            }
            if found.isEmpty, !results.isEmpty {
                let seen = results.flatMap { $0.interfaces.map(\.name) }
                log("MacBook found on \(Set(seen).sorted().joined(separator: ", ")) but not \(policy.summary). Check the cable, or change Connect over on both Macs.")
            }
            self.found = found
            self.knownMacs.formUnion(found.keys)
            self.publishMacs()
            self.chooseMac(mayWait: true)
        }
        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state { log("Discovery failed: \(error)") }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    /// Connects to one of the Macs the search has found: the one chosen if it is there, else another.
    private func chooseMac(mayWait: Bool) {
        guard connection == nil, let browser else { return }
        let available = found.keys.filter { PairingKey.load(forMac: $0) != nil }
        guard !available.isEmpty else { return }
        let preferred = Prefs.defaults.string(forKey: Prefs.selectedMac)
        let wanted = avoidMac == nil ? preferred : nil
        // Bonjour reports Macs one at a time. The Mac that is wanted (or, after a refusal, any other Mac) gets a
        // moment to appear before the iMac settles for what is there.
        let settled = avoidMac.map { avoid in available.contains { $0 != avoid } } ?? (wanted.map(available.contains) ?? true)
        if !settled, mayWait, knownMacs.union(PairingKey.pairedMacs()).count > 1 {
            guard !waitingForOtherMac else { return }
            waitingForOtherMac = true
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.browser === browser else { return }
                self.chooseMac(mayWait: false)
            }
            return
        }
        guard let name = MacChoice.pick(available: available, preferred: preferred, avoid: avoidMac),
              let match = found[name], let macKey = PairingKey.load(forMac: name) else { return }
        if let preferred, preferred != name {
            log("\(preferred) \(found[preferred] == nil ? "is not there" : "refused the connection"). Showing \(name).")
        }
        browser.cancel()
        self.browser = nil
        currentMac = name
        currentKey = macKey
        publishMacs()
        let params = makeTCPParameters(key: macKey)
        if let iface = match.interface { params.requiredInterface = iface }
        open(match.result.endpoint, params: params)
    }

    /// Tells the window which Macs there are to choose from, and which one is shown or chosen.
    private func publishMacs() {
        let names = knownMacs.union(PairingKey.pairedMacs()).sorted()
        let selected = currentMac ?? Prefs.defaults.string(forKey: Prefs.selectedMac)
        DispatchQueue.main.async { self.onMacs?(names, selected) }
    }

    /// The person chose which Mac to show. It is saved, and the iMac goes to that Mac now.
    func setMac(_ name: String) {
        Prefs.defaults.set(name, forKey: Prefs.selectedMac)
        queue.async { [weak self] in
            guard let self else { return }
            if self.connection != nil, self.currentMac == name { return }     // already showing it
            log("Switching to \(name).")
            self.ended = false
            self.lastProgress = Date()
            self.stallReported = false
            self.reconnectBackoff = BackoffSchedule.clientAfterRefusal
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            if let active = self.connection { self.disconnected(nil, from: active) } else { self.connect() }
            self.avoidMac = nil
            self.publishMacs()
        }
    }

    /// Control-Option-Command-M: the next Mac in name order.
    func switchToNextMac() {
        queue.async { [weak self] in
            guard let self else { return }
            let showing = self.currentMac ?? Prefs.defaults.string(forKey: Prefs.selectedMac)
            guard let next = MacChoice.next(after: showing, in: Array(self.knownMacs.union(PairingKey.pairedMacs()))), next != showing else {
                log("No other Mac to switch to.")
                return
            }
            self.setMac(next)
        }
    }

    private func open(_ endpoint: NWEndpoint, params: NWParameters) {
        guard !stopped else { return }
        reconnectWork?.cancel()
        reconnectWork = nil
        let conn = NWConnection(to: endpoint, using: params)
        connection = conn
        event(.connecting)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === conn else { return }
            switch state {
            case .ready:
                guard negotiatedAsExpected(conn) else {
                    log("Refusing the connection: it did not negotiate the expected encryption (\(encryptionSummary(of: conn))).")
                    self.disconnected(nil, from: conn)
                    return
                }
                log("Connected to \(endpoint) via \(interfaceName(of: conn) ?? "unknown interface"), \(encryptionSummary(of: conn))")
                self.lastMessage = Date()
                self.gotServerData = false
                self.shownPicture = false
                self.rendererHealth.reset()
                self.sendHello()
                self.requestKeyframe(force: true)
                receiveMessages(on: conn,
                                onMessage: { [weak self] type, payload in
                                    guard let self, self.connection === conn else { return }
                                    self.handle(type, payload)
                                },
                                onClose: { [weak self] error in
                                    guard let self, self.connection === conn else { return }
                                    self.disconnected(error, from: conn)
                                })
            case .failed(let error):
                self.disconnected(error, from: conn)
            case .waiting(let error):
                log("Waiting to connect: \(error)")
                // macOS leaves a refused connection waiting and may never retry, so retry ourselves.
                self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.connection === conn else { return }
                    if case .ready = conn.state { return }
                    self.disconnected(error, from: conn)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
        // A connection that never gets going (a handshake nobody answers, an address that went stale) waits for ever
        // otherwise, and the client sits on "Connecting..." until it is quit.
        queue.asyncAfter(deadline: .now() + Client.connectTimeout) { [weak self] in
            guard let self, self.connection === conn else { return }
            if case .ready = conn.state { return }
            log("No answer from the MacBook after \(Int(Client.connectTimeout)) seconds. Trying again.")
            self.disconnected(nil, from: conn)
        }
    }

    private func disconnected(_ error: Error?, from expected: NWConnection? = nil, lost: Bool = false) {
        guard let conn = connection, expected == nil || expected === conn else { return }
        log("Disconnected\(error.map { ": \($0)" } ?? "")")
        conn.cancel()
        connection = nil
        format = nil
        awaitingKeyframe = true
        rendererHealth.reset()
        renderer.flush(removingDisplayedImage: true) { }
        DispatchQueue.main.async { self.view.setCursorPosition(nil) }
        cursorLogged = false
        let hadData = gotServerData
        event(lost ? .lost : .closed(hadData: hadData))
        captureMouse(false)
        if !hadData { avoidMac = currentMac }     // refused: the other Mac, if there is one, gets the next attempt
        if hadData {
            lastProgress = Date()
            stallReported = false
            reconnectBackoff = BackoffSchedule.clientAfterData
        }
        gotServerData = false   // so the watchdog leaves the next attempt alone until it has data
        guard !stopped, !ended else { return }
        let delay = reconnectBackoff.nextDelay()
        scheduleReconnect(after: delay)
    }

    /// The person chose a different way to connect. It is saved, and the search starts again that way.
    func setMode(_ mode: ConnectionMode) {
        mode.save()
        queue.async { [weak self] in
            guard let self else { return }
            self.options.policy = .mode(mode)
            self.ended = false
            self.reconnectBackoff = BackoffSchedule.clientAfterRefusal
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            log("Connect over: \(mode.title).")
            if let active = self.connection { self.disconnected(nil, from: active) } else { self.connect() }
        }
    }

    /// The person pressed Reconnect after the MacBook ended the connection.
    func reconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.ended = false
            self.lastProgress = Date()
            self.stallReported = false
            self.reconnectBackoff = BackoffSchedule.clientAfterRefusal
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.connect()
        }
    }

    /// Called when macOS wakes or the Thunderbolt Bridge returns, so recovery happens right away instead of waiting out timers.
    func recoverNow(reason: String) {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.connection == nil else { return }
            log("Refreshing connection after \(reason).")
            if self.ended {
                self.endedPollStartedAt = .distantPast
                return
            }
            self.reconnectBackoff.reset()
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.connect()
        }
    }

    /// Cleanly tears down sockets and timers before exiting so the MacBook sees a clean close right away.
    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            reconnectWork?.cancel(); reconnectWork = nil
            clientHeartbeatTimer?.cancel(); clientHeartbeatTimer = nil
            watchdog?.cancel(); watchdog = nil
            statsTimer?.cancel(); statsTimer = nil
            browser?.cancel(); browser = nil
            connection?.cancel(); connection = nil
            captureMouse(false)
        }
        if let observer = decodeFailureObserver {
            NotificationCenter.default.removeObserver(observer)
            decodeFailureObserver = nil
        }
    }

    private func sendHello() {
        connection?.send(content: frameMessage(.hello, hello.encode()), completion: .idempotent)
    }

    private func requestKeyframe(force: Bool = false) {
        // Avoid flooding the server while waiting for one keyframe to arrive.
        guard force || Date().timeIntervalSince(lastKeyframeRequest) > 0.5 else { return }
        lastKeyframeRequest = Date()
        connection?.send(content: frameMessage(.keyframeRequest, Data()), completion: .idempotent)
    }

    // MARK: Decoding (on queue)

    private func handle(_ rawType: UInt8, _ payload: Data) {
        lastMessage = Date()
        switch MessageType(rawValue: rawType) {
        case .notice:
            let text = String(decoding: payload.prefix(300), as: UTF8.self)
            log("The MacBook says: \(text)")
            event(.refused(text))
        case .ended:
            log("The MacBook ended the connection. Asking every \(Int(Client.endedPollSeconds)) seconds whether it allows connections again.")
            ended = true
            endedPollStartedAt = Date()
            event(.endedByMacBook)
        case .heartbeat:
            markServerData()
        case .cursorPosition:
            markServerData()
            if let position = try? CursorPosition.decode(payload) { DispatchQueue.main.async { self.view.setCursorPosition(position) } }
        case .cursorShape:
            if !cursorLogged { cursorLogged = true; log("The MacBook draws the pointer on this screen (pointer shape received).") }
            if let shape = try? CursorShape.decode(payload) { DispatchQueue.main.async { self.view.setCursorShape(shape) } }
        case .videoConfig:
            do {
                let config = try VideoConfig.decode(payload)
                format = makeFormat(config)
                if format == nil { log("Could not read video parameters") }
            } catch {
                log("Bad video config: \(error)")
            }
        case .videoFrame:
            markServerData()
            statFrames += 1
            statBytes += payload.count
            decodeFrame(payload)
        default:
            log("Ignoring message type \(rawType)")
        }
    }

    private func makeFormat(_ config: VideoConfig) -> CMVideoFormatDescription? {
        let buffers: [UnsafeMutablePointer<UInt8>] = config.parameterSets.map { set in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(set.count, 1))
            set.copyBytes(to: pointer, count: set.count)
            return pointer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = config.parameterSets.map(\.count)
        let extensions = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ] as CFDictionary

        var format: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: pointers.count,
            parameterSetPointers: pointers,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: Int32(config.nalUnitHeaderLength),
            extensions: extensions,
            formatDescriptionOut: &format)
        return status == noErr ? format : nil
    }

    private func decodeFrame(_ payload: Data) {
        guard payload.count > VideoFrameHeader.size else { return }
        let isKeyframe = payload[payload.startIndex] & 1 == 1
        let frameData = payload.dropFirst(VideoFrameHeader.size)
        guard !frameData.isEmpty else { return }

        switch rendererHealth.check(isReadyForMoreMediaData: renderer.isReadyForMoreMediaData,
                                    statusFailed: renderer.status == .failed,
                                    requiresFlush: renderer.requiresFlushToResumeDecoding) {
        case .flushAndRequestKeyframe:
            log("Decoder reset\(renderer.error.map { ": \($0.localizedDescription)" } ?? "")")
            renderer.flush()
            awaitingKeyframe = true
            if !isKeyframe {
                requestKeyframe(force: true)
                return
            }
        case .dropAndWait:
            return
        case .enqueue:
            break
        }
        if awaitingKeyframe && !isKeyframe {
            requestKeyframe()
            return
        }
        guard let format else {
            requestKeyframe()
            return
        }

        // Copy the frame into a block buffer the decoder owns.
        let length = frameData.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return }
        let copyStatus = frameData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var sample: CMSampleBuffer?
        var sampleSize = length
        guard CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample) == noErr,
              let sample else { return }

        // Show each frame as soon as it is decoded, with no presentation clock or buffering.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        renderer.enqueue(sample)
        if isKeyframe { awaitingKeyframe = false }
        if !shownPicture {
            shownPicture = true
            event(.pictureShown)
        }
    }

    /// The first heartbeat or frame of a connection tells the model the MacBook is really talking.
    private func markServerData() {
        guard !gotServerData else { return }
        gotServerData = true
        avoidMac = nil
        // A Mac reached with the key from before there could be two gets that key under its own name, so it is
        // listed as paired and can be switched to when it is not in sight.
        if let mac = currentMac, let macKey = currentKey, PairingKey.load(from: PairingKey.url(forMac: mac)) == nil {
            try? PairingKey.store(macKey, at: PairingKey.url(forMac: mac))
            publishMacs()
        }
        lastProgress = Date()
        stallReported = false
        reconnectBackoff = BackoffSchedule.clientAfterRefusal
        captureMouse(true)
        event(.dataReceived)
    }
}

// MARK: - Start up

let app = NSApplication.shared
app.setActivationPolicy(.regular)

let screens = NSScreen.screens
guard !screens.isEmpty else { log("No screen found"); exit(1) }
let screen = screens[min(max(options.screenIndex, 0), screens.count - 1)]

let window: NSWindow
if options.windowed {
    window = KeyableWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered, defer: false)
    window.title = "tbdisplay"
    window.center()
} else {
    window = KeyableWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
    window.setFrame(screen.frame, display: true)
    window.level = .screenSaver
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
}
window.backgroundColor = .black
window.isReleasedWhenClosed = false

let videoView = VideoView(frame: window.contentLayoutRect)
videoView.autoresizingMask = [.width, .height]
window.contentView = videoView
window.makeFirstResponder(videoView)

// Outside --windowed there are two things to show: the setup window while nothing is streaming, and the
// full-screen picture once it is. The model decides which.
let setupWindow: SetupWindow? = options.windowed ? nil : SetupWindow()
UpdateController.shared.checkAtLaunchIfDue()
var cursorHidden = false
let displayAwake = DisplayAwake()      // held only while a picture is streaming
func present(_ model: ClientModel) {
    displayAwake.set(model.keepsDisplayAwake)
    guard let setupWindow else {
        videoView.setStatus(model.statusMessage.isEmpty ? nil : model.statusMessage)
        return
    }
    setupWindow.update(model)
    switch model.presentation {
    case .fullScreen:
        setupWindow.window.orderOut(nil)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(videoView)
        if !cursorHidden { cursorHidden = true; _ = CGDisplayHideCursor(CGMainDisplayID()) }
    case .setupWindow:
        window.orderOut(nil)
        if cursorHidden { cursorHidden = false; _ = CGDisplayShowCursor(CGMainDisplayID()) }
        setupWindow.window.makeKeyAndOrderFront(nil)
    }
    app.activate(ignoringOtherApps: true)
}
// macOS ignores a hide from an app that is not the active one, so it is repeated on becoming active.
NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
    guard cursorHidden else { return }
    _ = CGDisplayShowCursor(CGMainDisplayID())     // one hide is matched by one show
    _ = CGDisplayHideCursor(CGMainDisplayID())
}
if options.windowed { window.makeKeyAndOrderFront(nil) }
let reportWindow = ReportWindow()
reportWindow.extra = { MacBookProbe.run(policy: options.policy) }
setupWindow?.onCheck = { reportWindow.show() }
let pairingController = PairingGuestController()
pairingController.onChange = { setupWindow?.pairing = $0 }
pairingController.onPaired = { client.setMac($0) }        // the Mac just paired is the one to show
if let setupWindow {
    setupWindow.onPairingAnswer = { pairingController.answer($0) }
    setupWindow.pairButton.target = pairingController
    setupWindow.pairButton.action = #selector(PairingGuestController.pairPressed)
}
let checklistWindow = ChecklistWindow(role: .client) { action in
    switch action {
    case .openSettings(let url): NSWorkspace.shared.open(url)
    case .startPairing: pairingController.start()
    case .checkConnection: reportWindow.show()
    }
}
present(ClientModel())
if setupWindow != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { checklistWindow.showIfNeeded() } }

PowerLog.start()

// A minimal menu so Cmd-Q works.
let mainMenu = NSMenu()
let appItem = NSMenuItem()
mainMenu.addItem(appItem)
let appMenu = NSMenu()
let quitItem = NSMenuItem(title: "Quit tbdisplay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appMenu.addItem(quitItem)
final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}
let switchAction = MenuAction { client.switchToNextMac() }
let switchItem = NSMenuItem(title: "Switch to Next Mac", action: #selector(MenuAction.fire), keyEquivalent: "m")
switchItem.keyEquivalentModifierMask = [.control, .option, .command]
switchItem.target = switchAction
appMenu.addItem(switchItem)
appItem.submenu = appMenu
app.mainMenu = mainMenu

let client = Client(options: options, screen: screen, view: videoView)
let cleanQuit = {
    log("Quitting")
    client.stop()
    displayAwake.set(false)
    if cursorHidden { cursorHidden = false; _ = CGDisplayShowCursor(CGMainDisplayID()) }
    _ = CGAssociateMouseAndMouseCursorPosition(1)   // give the iMac pointer back
    NSApp.terminate(nil)
}
videoView.onQuit = cleanQuit
setupWindow?.onQuit = cleanQuit
NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
    client.stop()
    displayAwake.set(false)
    _ = CGAssociateMouseAndMouseCursorPosition(1)
}
if !options.windowed {
    NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
        let currentScreens = NSScreen.screens
        guard !currentScreens.isEmpty else { return }
        let active = currentScreens[min(max(options.screenIndex, 0), currentScreens.count - 1)]
        window.setFrame(active.frame, display: true)
    }
}
PowerLog.onDidWake = { client.recoverNow(reason: "wake") }
PowerLog.onBridgeCameUp = { client.recoverNow(reason: "Thunderbolt Bridge came up") }

var clientSignalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { cleanQuit() }
    source.resume()
    clientSignalSources.append(source)
}

client.onModel = present
setupWindow?.onReconnect = { client.reconnect() }
setupWindow?.onModeChange = { client.setMode($0) }
setupWindow?.onMacChange = { client.setMac($0) }
client.onMacs = { setupWindow?.setMacs($0, selected: $1) }
videoView.onSwitchMac = { client.switchToNextMac() }
/// Everything on the main thread that depends on whether this Mac's keyboard and mouse are sent.
func applyInput(_ on: Bool) {
    videoView.onInput = on ? { client.sendInput($0) } : nil
    window.acceptsMouseMovedEvents = on
    // While they are sent, plain Command-Q belongs to the MacBook.
    quitItem.keyEquivalentModifierMask = on ? [.control, .option, .command] : [.command]
}
applyInput(options.input)
setupWindow?.inputBox.state = options.input ? .on : .off
setupWindow?.inputBox.isEnabled = !args.flag("input")     // --input forces it on
setupWindow?.onInputChange = { on in
    Prefs.defaults.set(on, forKey: Prefs.sendInput)
    client.setInput(on)
    applyInput(on)
}
client.start()

app.run()
