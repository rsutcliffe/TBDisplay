// Keeps the virtual display for a few seconds after a connection drops, so a blip does not send every window
// back to the MacBook screen. No window code, so it can be tested. Main thread only.

import Foundation

final class DisplayHold<Item> {
    struct Spec: Equatable { let width, height, fps, scale: Int; let hiDPI: Bool }

    static var seconds: TimeInterval { 10 }

    private var held: (item: Item, spec: Spec)?
    private var generation = 0      // an expiry timer only removes what it was started for
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private let remove: (Item) -> Void

    init(schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { seconds, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
         },
         remove: @escaping (Item) -> Void) {
        self.schedule = schedule
        self.remove = remove
    }

    func put(_ item: Item, _ spec: Spec) {
        drop()
        held = (item, spec)
        let mine = generation
        schedule(Self.seconds) { [weak self] in
            if self?.generation == mine { self?.drop() }
        }
    }

    /// The held display if it fits, else nil. One that does not fit is removed, so a new one can be made.
    func take(_ spec: Spec) -> Item? {
        guard let held else { return nil }
        guard held.spec == spec else { drop(); return nil }
        self.held = nil
        generation += 1
        return held.item
    }

    /// Removes the held display now.
    func drop() {
        generation += 1
        guard let held else { return }
        self.held = nil
        remove(held.item)
    }
}
