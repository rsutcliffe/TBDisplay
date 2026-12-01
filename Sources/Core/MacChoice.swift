// Which Mac the iMac shows when more than one is in reach. No sockets or windows here, so it can be tested.

enum MacChoice {
    /// Which Mac to connect to: the preferred one if it is there, else the first by name.
    /// `avoid` is the Mac whose last attempt was refused. It is passed over when another is there, so one Mac
    /// that says no (not paired, or paused) cannot keep the iMac from the other.
    static func pick(available: [String], preferred: String?, avoid: String?) -> String? {
        let others = available.filter { $0 != avoid }
        let names = others.isEmpty ? available : others
        if let preferred, names.contains(preferred) { return preferred }
        return names.min()
    }

    /// The Mac after `current` in name order, wrapping round. Nil when there is nothing to switch to.
    static func next(after current: String?, in names: [String]) -> String? {
        let sorted = Set(names).sorted()
        guard let current, let index = sorted.firstIndex(of: current) else { return sorted.first }
        return sorted.count > 1 ? sorted[(index + 1) % sorted.count] : nil
    }
}
