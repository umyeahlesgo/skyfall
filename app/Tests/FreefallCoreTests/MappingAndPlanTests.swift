import Foundation
import Testing
@testable import FreefallCore

@Suite struct MappingAndPlanTests {
    let main = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2)

    @Test func frameSizeCapsLongEdge() {
        let (w, h) = Mapping.frameSize(widthPt: 1512, heightPt: 982, scale: 2)
        #expect(w == 1280)
        #expect(h == 831)
        let (w2, h2) = Mapping.frameSize(widthPt: 800, heightPt: 600, scale: 1)
        #expect(w2 == 800 && h2 == 600)
    }

    @Test func toGlobalAndBack() {
        let m = Mapping(shotW: 1280, shotH: 831, display: main)
        let p = m.toGlobal(640, 415)
        #expect(abs(p.x - 756.6) < 0.2)
        #expect(abs(p.y - 491.0) < 0.6)
        let s = m.toShot(p.x, p.y)
        #expect(s?.x == 640)
        #expect(s?.y == 415)
        // clamps outside points
        let c = m.toGlobal(-50, 99999)
        #expect(c.x > 0 && c.y < 982)
    }

    @Test func secondaryDisplayWithNegativeOrigin() {
        let left = DisplayGeometry(id: 2, x: -1920, y: -200, widthPt: 1920, heightPt: 1080, scale: 1)
        let m = Mapping(shotW: 1280, shotH: 720, display: left)
        let p = m.toGlobal(0, 0)
        #expect(abs(p.x - (-1919.2)) < 0.1)
        #expect(abs(p.y - (-199.25)) < 0.06)
        #expect(m.toShot(10, 10) == nil)  // that point is on the main display
        #expect(left.contains(-5, 0))
        #expect(!left.contains(5, 0))
    }

    @Test func planClickAndDouble() throws {
        var held = HeldState()
        let m = Mapping(shotW: 1512, shotH: 982, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 1))
        let evs = try EventPlanner.plan(.click(x: 10, y: 20, button: .left, count: 1), mapping: m, held: &held)
        #expect(evs.map(\.kind) == [.mouseMove, .mouseDown, .mouseUp])
        #expect(evs[1].x == 10.5)
        let dbl = try EventPlanner.plan(.double(x: 10, y: 20), mapping: m, held: &held)
        #expect(dbl.filter { $0.kind == .mouseDown }.map(\.clickState) == [1, 2])
        #expect(throws: EventPlanner.PlanError.noMapping) { try EventPlanner.plan(.move(x: 1, y: 1), mapping: nil, held: &held) }
    }

    @Test func planPressWithHeldModifier() throws {
        var held = HeldState()
        _ = try EventPlanner.plan(.hold(key: "shift"), mapping: nil, held: &held)
        #expect(held.flags == 0x0002_0000)
        let evs = try EventPlanner.plan(.press(keys: ["cmd", "t"]), mapping: nil, held: &held)
        #expect(evs.map(\.describe) == [
            "key_down(cmd=0x37) flags=0x120000",
            "key_down(t=0x11) flags=0x120000",
            "key_up(t=0x11) flags=0x120000",
            "key_up(cmd=0x37) flags=0x20000",
        ])
    }

    @Test func holdMouseMakesMoveADrag() throws {
        var held = HeldState()
        let m = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1))
        _ = try EventPlanner.plan(.holdMouse(button: .left), mapping: m, held: &held)
        let mv = try EventPlanner.plan(.move(x: 50, y: 50), mapping: m, held: &held)
        #expect(mv.first?.kind == .mouseDrag)
        _ = try EventPlanner.plan(.hold(key: "cmd"), mapping: nil, held: &held)
        #expect(held.names == ["cmd", "mouse_left"])
        let rel = EventPlanner.releaseAll(&held)
        #expect(rel.map(\.kind) == [.mouseUp, .keyUp])
        #expect(held.isEmpty)
    }

    @Test func releaseAllAtThePressPointDragsBackThenLetsGoThere() {
        var held = HeldState()
        held.button = .left
        held.keys = ["shift"]
        let rel = EventPlanner.releaseAll(&held, at: (x: 10, y: 72))
        #expect(rel.map(\.kind) == [.mouseDrag, .mouseUp, .keyUp])
        #expect(rel[0].x == 10 && rel[0].y == 72 && rel[1].x == 10 && rel[1].y == 72)
        #expect(held.isEmpty)
    }

    @Test func typeChunksAt20UTF16Units() throws {
        var held = HeldState()
        let text = String(repeating: "a", count: 45)
        let evs = try EventPlanner.plan(.type(text: text), mapping: nil, held: &held)
        #expect(evs.map { $0.text?.count ?? 0 } == [20, 20, 5])
        // emoji are 2 UTF-16 units and must not be split
        let e = try EventPlanner.plan(.type(text: String(repeating: "\u{1F600}", count: 11)), mapping: nil, held: &held)
        #expect(e.map { $0.text?.utf16.count ?? 0 } == [20, 2])
    }

    @Test func scrollDirection() throws {
        var held = HeldState()
        let m = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1))
        let evs = try EventPlanner.plan(.scroll(x: 5, y: 5, dx: 0, dy: 120), mapping: m, held: &held)
        let scrollTicks = evs.filter { $0.kind == .scroll }
        #expect(scrollTicks.count == EventPlanner.scrollSteps)
        #expect(scrollTicks.map(\.dy) == [-30, -30, -30, -30])
        #expect(scrollTicks.reduce(0) { $0 + $1.dy } == -120)
        let small = try EventPlanner.plan(.scroll(x: 5, y: 5, dx: 0, dy: -5), mapping: m, held: &held)
        let smallTicks = small.filter { $0.kind == .scroll }
        #expect(smallTicks.reduce(0) { $0 + $1.dy } == 5)
        #expect(smallTicks.allSatisfy { $0.dy > 0 })
    }

    @Test func dragEmitsElectronSafeHoverHoldThresholdBreakScaledStepsAndSettle() throws {
        var held = HeldState()
        let m = Mapping(shotW: 1000, shotH: 1000, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 1000, scale: 1))
        // Short drag (~89 px): steps clamp to min 16 + 1 threshold-break drag = 17 drags
        let evs = try EventPlanner.plan(.drag(x1: 10, y1: 10, x2: 90, y2: 50), mapping: m, held: &held)
        #expect(evs[0].kind == .mouseMove)
        #expect(evs[1] == OSEvent(.sleep, ms: 40))
        #expect(evs[2].kind == .mouseDown)
        #expect(evs[3] == OSEvent(.sleep, ms: 70))
        // Threshold-break 4px step along vector + 16ms sleep
        #expect(evs[4].kind == .mouseDrag)
        #expect(evs[5] == OSEvent(.sleep, ms: 16))
        let ax = evs[0].x!, ay = evs[0].y!
        let kx = evs[4].x!, ky = evs[4].y!
        #expect(abs(hypot(kx - ax, ky - ay) - 4.0) < 0.05)

        let drags = evs.filter { $0.kind == .mouseDrag }
        #expect(drags.count == 17)
        #expect(evs[evs.count - 2] == OSEvent(.sleep, ms: 50))
        #expect(evs[evs.count - 1].kind == .mouseUp)
        #expect(drags.last?.x == evs.last?.x && drags.last?.y == evs.last?.y)

        // Medium drag (350 px -> Int(350/14) = 25 steps + 1 threshold break = 26 drags)
        let med = try EventPlanner.plan(.drag(x1: 10, y1: 10, x2: 360, y2: 10), mapping: m, held: &held)
        #expect(med.filter { $0.kind == .mouseDrag }.count == 26)

        // Long drag (800 px -> clamped to max 36 steps + 1 threshold break = 37 drags)
        let long = try EventPlanner.plan(.drag(x1: 10, y1: 10, x2: 810, y2: 10), mapping: m, held: &held)
        #expect(long.filter { $0.kind == .mouseDrag }.count == 37)
    }

    @Test func typeEmitsRealReturnAndTabKeystrokes() throws {
        var held = HeldState()
        let evs = try EventPlanner.plan(.type(text: "a\nb\tc"), mapping: nil, held: &held)
        #expect(evs.map(\.kind) == [
            .unicode,
            .keyDown, .keyUp,
            .unicode,
            .keyDown, .keyUp,
            .unicode,
        ])
        #expect(evs[0].text == "a")
        #expect(evs[1].key == "return" && evs[2].key == "return")
        #expect(evs[3].text == "b")
        #expect(evs[4].key == "tab" && evs[5].key == "tab")
        #expect(evs[6].text == "c")
    }

    @Test func processIdentityIsHashable() {
        let a = ProcessIdentity(pid: 100, startSec: 1_700_000_000, startUsec: 42)
        let b = ProcessIdentity(pid: 100, startSec: 1_700_000_000, startUsec: 42)
        let c = ProcessIdentity(pid: 100, startSec: 1_700_000_001, startUsec: 42)
        let set: Set<ProcessIdentity> = [a, b, c]
        #expect(set.count == 2)
        #expect(set.contains(a) && set.contains(c))
    }
}
