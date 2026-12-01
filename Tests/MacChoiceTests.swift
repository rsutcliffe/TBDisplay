// Which Mac the iMac shows when more than one is on the cable, and the pairing key kept for each.

import Foundation
#if canImport(TBCore)
@testable import TBCore
#endif

func runMacChoiceTests() {
    // Which Mac to connect to
    check(MacChoice.pick(available: ["Air", "Pro"], preferred: "Pro", avoid: nil) == "Pro", "the chosen Mac is used when it is there")
    check(MacChoice.pick(available: ["Pro", "Air"], preferred: "Studio", avoid: nil) == "Air", "a chosen Mac that is away gives the first of the others by name")
    check(MacChoice.pick(available: ["Pro", "Air"], preferred: nil, avoid: nil) == "Air", "with no choice made the order does not depend on arrival")
    check(MacChoice.pick(available: ["Air", "Pro"], preferred: "Pro", avoid: "Pro") == "Air", "a Mac that has just refused is passed over when another is there")
    check(MacChoice.pick(available: ["Pro"], preferred: "Pro", avoid: "Pro") == "Pro", "a Mac that has just refused is tried again when it is the only one")
    check(MacChoice.pick(available: [], preferred: "Pro", avoid: nil) == nil, "no Macs gives no choice")

    // The switch shortcut
    check(MacChoice.next(after: "Air", in: ["Pro", "Air"]) == "Pro", "next goes on in name order")
    check(MacChoice.next(after: "Pro", in: ["Pro", "Air"]) == "Air", "next wraps round from the last to the first")
    check(MacChoice.next(after: nil, in: ["Pro", "Air"]) == "Air", "with nothing showing, next is the first by name")
    check(MacChoice.next(after: "Gone", in: ["Pro", "Air"]) == "Air", "a Mac that is no longer known gives the first by name")
    check(MacChoice.next(after: "Air", in: ["Air"]) == nil, "one Mac has nothing to switch to")
    check(MacChoice.next(after: nil, in: []) == nil, "no Macs has nothing to switch to")

    // A pairing key for each Mac, beside the key from before there could be two
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let base = dir.appendingPathComponent("pairing-key")
    check(!PairingKey.hasAny(base: base), "an empty folder holds no key")
    check(PairingKey.load(forMac: "Air", base: base) == nil && PairingKey.load(forMac: nil, base: base) == nil, "no key is found where there is none")

    let odd = "Richard’s Mac/Book: Pro"
    let oddKey = try! PairingKey.create(at: PairingKey.url(forMac: odd, base: base))
    check(PairingKey.url(forMac: odd, base: base).deletingLastPathComponent() == dir.appendingPathComponent("keys"), "a Mac's name never leaves the keys folder")
    check(PairingKey.load(forMac: odd, base: base) == oddKey, "a Mac's own key reads back, whatever is in its name")
    check(PairingKey.pairedMacs(base: base) == [odd], "the paired Mac is listed by its real name")
    check(PairingKey.hasAny(base: base), "a key for one Mac counts as having a key")
    check(PairingKey.load(forMac: "Air", base: base) == nil, "one Mac's key is not offered to another")
    check(PairingKey.load(forMac: nil, base: base) == oddKey, "with no name and no earlier key, the first paired Mac's key is used")

    let earlier = try! PairingKey.create(at: base)
    check(PairingKey.load(forMac: "Air", base: base) == earlier, "a Mac with no key of its own uses the earlier key")
    check(PairingKey.load(forMac: odd, base: base) == oddKey, "a Mac's own key wins over the earlier key")
    check(PairingKey.load(forMac: nil, base: base) == earlier, "with no name the earlier key is used")
    _ = try! PairingKey.create(at: PairingKey.url(forMac: "Air", base: base))
    check(PairingKey.pairedMacs(base: base) == ["Air", odd], "paired Macs are listed in name order")
}
