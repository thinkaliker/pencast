// Run with mac/test.sh.
import Foundation
import CoreGraphics

var failures = 0, checks = 0
func check(_ ok: Bool, _ what: String) { checks += 1; if !ok { failures += 1; print("FAIL " + what) } }
func near(_ a: CGPoint, _ x: Double, _ y: Double) -> Bool { return abs(Double(a.x) - x) < 0.001 && abs(Double(a.y) - y) < 0.001 }

// display mapping
let wide = CGRect(x: 0, y: 0, width: 1600, height: 900), tall = CGRect(x: 100, y: 50, width: 1000, height: 1000)
check(near(mapToDisplay(0.5, 0.5, bounds: wide, surfaceAspect: 1.5), 800, 450), "centre maps to centre")
check(near(mapToDisplay(0.25, (1 - 1.5 / (16.0 / 9)) / 2, bounds: wide, surfaceAspect: 1.5), 400, 0), "top bar edge maps to the top")
check(near(mapToDisplay(0, 0, bounds: tall, surfaceAspect: 1.5), 100, 50), "outside the side bar clamps to the display")

// addresses
check(hostAddress("127.0.0.1") == in_addr_t(0x7F000001).bigEndian, "a plain IPv4 address is accepted")
for bad in [nil, "", "0.0.0.0", "255.255.255.255", "mac.local", "100.64.0", "100.64.0.1 ", "100.64.0.256", "::1"] as [String?] {
    check(hostAddress(bad) == nil, "address \(bad ?? "nil") is refused")
}

// packets
func parse(_ s: String) -> Packet? { return parsePacket(ArraySlice(Array(s.utf8))) }
check(parse("0.12345 0.50000 0.5000 0.100 -0.200 3") == .pen(PenPacket(x: 0.12345, y: 0.5, pressure: 0.5, tiltX: 0.1, tiltY: -0.2, flags: 3)), "pen packet")
check(parse("0 0 0 0 0 0") == .pen(PenPacket()), "PenCast's lift packet")
check(parse("T 2 0.50000 0.25000 0.30000") == .touch(TouchPacket(count: 2, x: 0.5, y: 0.25, spread: 0.3)), "touch packet")
check(parse("T 0 0 0 0") == .touch(TouchPacket()), "PenCast's touch lift packet")
check(parse("-5 7 1e300 6.9 -6.9 1") == .pen(PenPacket(x: 0, y: 1, pressure: 1, tiltX: 1, tiltY: -1, flags: 1)), "pen numbers are clamped")
check(parse("T 1 -1 1e300 99") == .touch(TouchPacket(count: 1, x: 0, y: 1, spread: 2)), "touch numbers are clamped")
let malformed = ["", " ", "T", "T ", "T 1", "T 2 0.5 0.5", "T 2 0.5 0.5 0.1 0.1", "T nan 0 0 0", "T 1 nan 0 0", "T 2 0.5 0.5 inf",
    "T -1 0 0 0", "T 21 0 0 0", "T 1.5 0 0 0", "T 99999999999999999999 0 0 0", "0.5", "0.5 0.5 0 0 0", "0.5 0.5 0 0 0 1 1",
    "0.5 x 0.5 0 0 0 1", "nan 0.5 0 0 0 1", "0.5 inf 0 0 0 1", "0.5 0.5 -infinity 0 0 1", "0.5 0.5 0 nan 0 1", "0.5 0.5 0 0 1e999 1",
    "0.5 0.5 0 0 0 nan", "0.5 0.5 0 0 0 1e30", "0.5 0.5 0 0 0 -1", "0.5 0.5 0 0 0 16", "0.5  0.5 0 0 0 1", "0.5 0.5 0 0 0 1\n",
    "0.5 0.5 0 0 0 " + String(repeating: "0", count: 200) + "1"]
for m in malformed { check(parse(m) == nil, "refuses \"\(m.prefix(40))\"") }
check(parsePacket([0xFF, 0x00, 0x54, 0x20]) == nil, "refuses bytes that are not text")
for _ in 0..<200_000 {   // random packets, mostly near-valid: parsing must never trap or let a bad number through
    let words = ["T", "0", "1", "2", "0.5", "-1", "nan", "inf", "1e308", "-1e308", "9e18", "", "x", "15", "0x1p9"]
    let text = (0..<Int.random(in: 0...8)).map { _ in words.randomElement()! }.joined(separator: " ")
    switch parse(text) {
    case .pen(let p)?: if !(0...1 ~= p.x && 0...1 ~= p.y && 0...1 ~= p.pressure && -1...1 ~= p.tiltX && -1...1 ~= p.tiltY && 0...15 ~= p.flags) { check(false, "in range: \(text)") }
    case .touch(let t)?: if !(0...20 ~= t.count && 0...1 ~= t.x && 0...1 ~= t.y && 0...2 ~= t.spread) { check(false, "in range: \(text)") }
    case nil: break
    }
}

// strokes
func feed(_ s: inout PenState, _ x: Double, _ y: Double, _ flags: Int, _ pressure: Double = 0.5) -> [PenAction] {
    return s.handle(at: CGPoint(x: x, y: y), pressure: pressure, tiltX: 0, tiltY: 0, flags: flags)
}
var s = PenState()
check(feed(&s, 10, 10, 1).map { "\($0)".prefix(5) } == ["barre", "proxi", "hover"], "entering range: proximity, then hover")
check(feed(&s, 10, 10, 3).contains { if case .down = $0 { return true }; return false }, "tip down starts a stroke")
var drags = 0
for i in 1...20 { for a in feed(&s, 10 + Double(i) * 10, 10, 3) { if case .drag = a { drags += 1 } } }
check(drags == 17, "a moving stroke drags, with 3 samples held back (got \(drags))")
let lift = feed(&s, 210, 10, 0)
check(lift.contains { if case .up = $0 { return true }; return false }, "tip up ends the stroke")
check(lift.last == .proximity(enter: false, at: CGPoint(x: 210, y: 10), eraser: false), "leaving range ends proximity last")
check(!s.inRange && !s.tip, "nothing held after the pen leaves")
check(feed(&s, 10, 10, 5).first == .barrel(true), "barrel is reported while in range")
check(feed(&s, 10, 10, 4).first == .barrel(false), "barrel is released out of range")

// losing the pen
var lost = PenState()
check(lost.release() == [], "nothing to release before the pen is seen")
_ = feed(&lost, 10, 10, 15)
for i in 1...9 { _ = feed(&lost, 10 + Double(i) * 10, 10, 15) }
let released = lost.release()
check(released.first == .barrel(false), "release lets go of the barrel first")
check(released.filter { if case .up = $0 { return true }; return false }.count == 1, "release ends the stroke once")
check(released.last == .proximity(enter: false, at: CGPoint(x: 100, y: 10), eraser: true), "release leaves proximity where the pen was last seen")
check(!lost.inRange && !lost.tip && lost.release() == [], "a second release does nothing")
check(feed(&lost, 50, 50, 3).contains { if case .down = $0 { return true }; return false }, "a returning pen starts a new stroke")
_ = lost.release(); _ = feed(&lost, 5, 5, 1)
check(lost.release() == [.barrel(false), .proximity(enter: false, at: CGPoint(x: 5, y: 5), eraser: false)], "releasing a hover only leaves proximity")
_ = feed(&lost, 0, 0, 3); _ = feed(&lost, 1, 1, 3)
check(lost.release().last == .proximity(enter: false, at: CGPoint(x: 1, y: 1), eraser: false), "a barely moved pen leaves from its latest position")

// settings
func timeout(_ s: String?) -> Int? { return numberSetting(s, 500, 50...10_000) }
func smoothing(_ s: String?) -> Double? { return numberSetting(s, 0.45, 0...0.9) }
check(timeout(nil) == 500 && timeout("") == 500 && timeout("250") == 250, "a whole-number setting")
for bad in ["0", "-1", "49", "10001", "abc", "1.5", " 60"] { check(timeout(bad) == nil, "timeout \(bad) is refused") }
check(smoothing(nil) == 0.45 && smoothing("") == 0.45 && smoothing("0") == 0 && smoothing("0.9") == 0.9, "a fractional setting")
for bad in ["-0.1", "0.91", "1", "nan", "inf", "0,45", "off"] { check(smoothing(bad) == nil, "smoothing \(bad) is refused") }

// stroke filter
let off = StrokeFilter(smoothing: 0, hold: 0, startZone: 0, minMove: 0)
func stroke(_ filter: StrokeFilter, _ xs: [Double]) -> [Double] {   // the x of every move, then of the lift
    var s = PenState(); s.filter = filter
    var out: [Double] = []
    for (i, x) in (xs + [xs.last!]).enumerated() {
        for a in feed(&s, x, 10, i < xs.count ? 3 : 1) {
            if case .drag(let q) = a { out.append(Double(q.point.x)) } else if case .up(let q) = a { out.append(Double(q.point.x)) }
        }
    }
    return out
}
func only(_ change: (inout StrokeFilter) -> Void) -> StrokeFilter { var f = off; change(&f); return f }
check(StrokeFilter() == StrokeFilter(smoothing: 0.45, hold: 3, startZone: 3, minMove: 0.6), "the filter's standard values")
check(stroke(off, [10, 10.1, 10.1, 10.3, 10.2]) == [10.1, 10.1, 10.3, 10.2, 10.2], "all off: every sample goes straight through")
check(stroke(only { $0.smoothing = 0.5 }, [0, 8, 8, 8]) == [4, 6, 7, 7], "smoothing keeps its share of the previous position")
check(stroke(only { $0.hold = 2 }, [0, 10, 20, 30, 40, 35]) == [10, 20, 30, 40, 40], "hold drops a hook that is shorter than it")
check(stroke(only { $0.hold = 2 }, [0, 10, 20, 30, 40, 35, 30]) == [10, 20, 30, 40, 35, 30, 30], "but not one as long as it")
check(stroke(off, [0, 10, 20, 30, 40, 35]) == [10, 20, 30, 40, 35, 35], "without hold the hook stays")
check(stroke(only { $0.startZone = 5 }, [0, 2, 4, 6, 7]) == [6, 7, 7], "the start zone swallows the first small moves")
check(stroke(only { $0.minMove = 2 }, [0, 1, 2, 3, 4.5]) == [2, 4.5, 4.5], "the minimum move skips smaller ones")
var straight = PenState(), wrong = 0; straight.filter = off
for _ in 0..<50_000 {   // all off, random strokes: what goes in comes out, one event per packet, unchanged
    let p = CGPoint(x: .random(in: 0...1512), y: .random(in: 0...982)), pr = Double.random(in: 0.01...1), flags = [1, 3, 3, 3, 3, 3].randomElement()!
    let was = straight.tip
    let a = straight.handle(at: p, pressure: pr, tiltX: 0.25, tiltY: -0.5, flags: flags), want = PenSample(point: p, pressure: pr, tiltX: 0.25, tiltY: -0.5)
    switch a.last! {
    case .down(let q): if was || flags != 3 || q != want { wrong += 1 }
    case .drag(let q): if !was || flags != 3 || q != want { wrong += 1 }
    case .up: if !was || flags != 1 { wrong += 1 }
    case .hover(let q): if was || flags != 1 || q.point != p { wrong += 1 }
    default: wrong += 1
    }
}
check(wrong == 0, "all off: positions, pressure and tilt are unchanged (\(wrong) wrong)")

// tilt
func tilts(_ x: Double, _ y: Double, _ wantX: Double, _ wantY: Double) -> Bool { let t = appTilt(x: x, y: y); return abs(t.x - wantX) < 1e-9 && abs(t.y - wantY) < 1e-9 }
check(tilts(0, 0, 0, 0), "an upright pen has no tilt")
check(tilts(45.0 / 90, -30.0 / 90, 45.0 / 60, 30.0 / 60), "45 degrees right and 30 away keep their angles, away is positive")
check(tilts(-60.0 / 90, 60.0 / 90, -1, -1), "60 degrees is full tilt")
check(tilts(80.0 / 90, -1, 1, 1), "past 60 degrees stays at full tilt")

// eraser end
func kinds(_ a: [PenAction]) -> String {
    return a.compactMap {
        switch $0 {
        case .barrel: return nil
        case .proximity(let enter, _, let eraser): return (enter ? "enter" : "leave") + (eraser ? "-eraser" : "-pen")
        case .down: return "down"
        case .drag: return "drag"
        case .up: return "up"
        case .hover: return "hover"
        }
    }.joined(separator: " ")
}
var e = PenState()
check(kinds(feed(&e, 10, 10, 9)) == "enter-eraser hover", "eraser end hovers")
check(kinds(feed(&e, 10, 10, 11)) == "down", "eraser contact starts a stroke")
check(kinds(feed(&e, 10, 10, 9)) == "up", "lifting the eraser ends the stroke without leaving range")
check(kinds(feed(&e, 10, 10, 0)) == "leave-eraser", "a lift packet leaves as the end that entered")
_ = feed(&e, 10, 10, 1)
let flipped = feed(&e, 20, 10, 9)
check(kinds(flipped) == "leave-pen enter-eraser hover", "changing ends while hovering leaves and enters again")
check(flipped.contains(.proximity(enter: false, at: CGPoint(x: 10, y: 10), eraser: false)), "it leaves where the pen was last seen")
check(kinds(feed(&e, 20, 10, 1)) == "leave-eraser enter-pen hover", "and back again")
for i in 0...5 { _ = feed(&e, 20 + Double(i) * 10, 10, 3) }
check(kinds(feed(&e, 90, 10, 11)).hasSuffix("up leave-pen enter-eraser down"), "changing ends mid-stroke ends the stroke first")
_ = e.release()   // the packet that said the pen left range was lost: the eraser arrives while the pen still counts as in range
_ = feed(&e, 10, 10, 1)
check(kinds(feed(&e, 300, 300, 11)) == "leave-pen enter-eraser down", "a lost leave packet does not make the eraser draw as a pen")
check(kinds(e.release()) == "up leave-eraser", "a silent eraser is released as an eraser")

print(failures == 0 ? "\(checks) checks passed" : "\(failures) of \(checks) checks failed")
exit(failures == 0 ? 0 : 1)
