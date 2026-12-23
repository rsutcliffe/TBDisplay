import Foundation
#if canImport(TBCore)
@testable import TBCore
#endif

func runDisplayHoldTests() {
    var timers: [() -> Void] = []
    var removed: [String] = []
    let hold = DisplayHold<String>(schedule: { _, work in timers.append(work) }, remove: { removed.append($0) })
    let big = DisplayHold<String>.Spec(width: 4480, height: 2520, fps: 60, scale: 2, hiDPI: true)
    let small = DisplayHold<String>.Spec(width: 1920, height: 1080, fps: 60, scale: 1, hiDPI: true)

    hold.put("a", big)
    check(hold.take(big) == "a" && removed.isEmpty, "a reconnect with the same screen gets the display back")
    timers.removeFirst()()
    check(removed.isEmpty, "the timer of a display already taken back removes nothing")

    hold.put("b", big)
    check(hold.take(small) == nil && removed == ["b"], "a different screen removes the held display")

    removed = []; timers = []
    hold.put("c", big)
    timers.removeFirst()()
    check(removed == ["c"] && hold.take(big) == nil, "the display is removed when the time is up")

    removed = []; timers = []
    hold.put("d", big)
    hold.drop()
    check(removed == ["d"], "drop removes it at once")

    removed = []; timers = []
    hold.put("e", big)
    hold.put("f", big)
    timers.removeFirst()()
    check(removed == ["e"] && hold.take(big) == "f", "an older timer does not remove a newer display")
}
