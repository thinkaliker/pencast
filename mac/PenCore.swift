// PenCore: the parts of PenRelay that touch no system state, so mac/test.sh can test them without a tablet.
import Foundation
import CoreGraphics

struct PenPacket: Equatable { var x = 0.0, y = 0.0, pressure = 0.0, tiltX = 0.0, tiltY = 0.0, flags = 0 }
struct TouchPacket: Equatable { var count = 0, x = 0.0, y = 0.0, spread = 0.0 }
enum Packet: Equatable { case pen(PenPacket), touch(TouchPacket) }

// "x y pressure tiltX tiltY flags" or "T count centreX centreY spread"; nil for anything else. Every number that comes
// out is finite and in range, so later code can convert it to an integer without trapping.
func parsePacket(_ bytes: ArraySlice<UInt8>) -> Packet? {
    if bytes.count > 128 { return nil }   // real packets stay under 60
    var f = String(decoding: bytes, as: UTF8.self).split(separator: " ", omittingEmptySubsequences: false)
    func number(_ i: Int, _ range: ClosedRange<Double>) -> Double? {
        guard let v = Double(f[i]), v.isFinite else { return nil }
        return min(max(v, range.lowerBound), range.upperBound)
    }
    if f.first == "T" {
        f.removeFirst()
        guard f.count == 4, let n = Int(f[0]), (0...20).contains(n),
              let x = number(1, 0...1), let y = number(2, 0...1), let spread = number(3, 0...2) else { return nil }
        return .touch(TouchPacket(count: n, x: x, y: y, spread: spread))
    }
    guard f.count == 6, let x = number(0, 0...1), let y = number(1, 0...1), let pressure = number(2, 0...1),
          let tiltX = number(3, -1...1), let tiltY = number(4, -1...1), let flags = Int(f[5]), (0...15).contains(flags) else { return nil }
    return .pen(PenPacket(x: x, y: y, pressure: pressure, tiltX: tiltX, tiltY: tiltY, flags: flags))
}

struct PenSample: Equatable { var point: CGPoint, pressure: Double, tiltX: Double, tiltY: Double }

// tablet position (0..1) to a point on the display; the stream is letterboxed when the aspect ratios differ
func mapToDisplay(_ nx: Double, _ ny: Double, bounds b: CGRect, surfaceAspect: Double) -> CGPoint {
    let macAspect = Double(b.width / b.height)
    var x = nx, y = ny
    if macAspect > surfaceAspect { let h = surfaceAspect / macAspect; y = (ny - (1 - h) / 2) / h }   // bars top/bottom
    else { let w = macAspect / surfaceAspect; x = (nx - (1 - w) / 2) / w }                            // bars left/right
    return CGPoint(x: Double(b.minX) + min(max(x, 0), 1) * Double(b.width), y: Double(b.minY) + min(max(y, 0), 1) * Double(b.height))
}

// a dotted IPv4 address in network byte order; nil unless it names one specific host
func hostAddress(_ s: String?) -> in_addr_t? {
    var a = in_addr()
    guard let s = s, inet_pton(AF_INET, s, &a) == 1, a.s_addr != INADDR_ANY, a.s_addr != INADDR_BROADCAST else { return nil }
    return a.s_addr
}

// a number from the settings: the standard value if it is not set, nil if it is not a number of that type in the range
func numberSetting<T: LosslessStringConvertible & Comparable>(_ s: String?, _ standard: T, _ range: ClosedRange<T>) -> T? {
    guard let s = s, !s.isEmpty else { return standard }
    guard let v = T(s), range.contains(v) else { return nil }
    return v
}

// Tilt as the Mac's apps read it. Windows pens count to 90 degrees and towards the user as positive; Qt reads full tilt as
// 60 degrees, and macOS counts away from the user as positive.
func appTilt(x: Double, y: Double) -> (x: Double, y: Double) {
    func scaled(_ t: Double) -> Double { return min(max(t * 90 / 60, -1), 1) }
    return (scaled(x), -scaled(y))
}

enum PenAction: Equatable {
    case barrel(Bool)
    case proximity(enter: Bool, at: CGPoint, eraser: Bool)
    case down(PenSample), drag(PenSample), up(PenSample), hover(PenSample)
}

// What is done to a stroke before the app sees it. Each part costs some delay or detail, and 0 turns it off.
struct StrokeFilter: Equatable {
    var smoothing = 0.45   // how much of the previous position stays in each new one
    var hold = 3           // samples held back, and dropped at lift-off if they hook backwards (lift jitter folds art brushes into spikes)
    var startZone = 3.0    // points the pen must leave the down point by before the stroke moves (jitter at the start)
    var minMove = 0.6      // points between two moves
}

// Turns pen reports into the events to post, in order.
struct PenState {
    var filter = StrokeFilter()
    private(set) var inRange = false, tip = false
    private var sx = 0.0, sy = 0.0, held: [PenSample] = [], lastSent = CGPoint.zero, downAt = CGPoint.zero
    private var lastRaw = CGPoint.zero, lastEraser = false   // while in range, lastEraser is the end that entered

    mutating func handle(at raw: CGPoint, pressure: Double, tiltX: Double, tiltY: Double, flags: Int) -> [PenAction] {
        let nowIn = flags & 1 != 0 || flags & 2 != 0, nowTip = flags & 2 != 0, eraser = flags & 8 != 0
        // apps learn which end of the pen is in use only when it enters range, so changing ends means leaving and entering again
        var out = inRange && nowIn && eraser != lastEraser ? release() : []
        out.append(.barrel(nowIn && flags & 4 != 0))
        if nowTip && tip && filter.smoothing > 0 { sx += (Double(raw.x) - sx) * (1 - filter.smoothing); sy += (Double(raw.y) - sy) * (1 - filter.smoothing) }
        else { sx = Double(raw.x); sy = Double(raw.y) }
        let p = CGPoint(x: sx, y: sy)
        let sample = PenSample(point: p, pressure: max(pressure, 0.01), tiltX: tiltX, tiltY: tiltY)
        if nowIn && !inRange { out.append(.proximity(enter: true, at: p, eraser: eraser)) }
        if nowTip && !tip { held = []; lastSent = p; downAt = p; out.append(.down(sample)) }
        else if nowTip {
            // start-of-stroke jitter: ignore samples until the pen has really left the down point
            if lastSent == downAt && hypot(p.x - downAt.x, p.y - downAt.y) < filter.startZone { lastRaw = raw; lastEraser = eraser; return out }
            held.append(sample)
            if held.count > filter.hold { drag(held.removeFirst(), &out) }
        }
        else if tip { lift(tiltX, tiltY, &out) }
        else if nowIn { out.append(.hover(PenSample(point: raw, pressure: 0, tiltX: tiltX, tiltY: tiltY))) }
        if !nowIn && inRange { out.append(.proximity(enter: false, at: raw, eraser: lastEraser)) }
        inRange = nowIn; tip = nowTip; lastRaw = raw; lastEraser = eraser
        return out
    }
    // the pen went silent: end whatever is held as if it had left range where it was last seen
    mutating func release() -> [PenAction] {
        return inRange ? handle(at: lastRaw, pressure: 0, tiltX: 0, tiltY: 0, flags: 0) : []
    }
    private mutating func drag(_ s: PenSample, _ out: inout [PenAction]) {
        if hypot(s.point.x - lastSent.x, s.point.y - lastSent.y) < filter.minMove { return }
        out.append(.drag(s)); lastSent = s.point
    }
    private mutating func lift(_ tiltX: Double, _ tiltY: Double, _ out: inout [PenAction]) {
        // lift-off: keep held samples only while they continue the stroke's direction
        var end = lastSent
        if let first = held.first {
            let dx0 = first.point.x - lastSent.x, dy0 = first.point.y - lastSent.y
            for s in held {
                let dx = s.point.x - end.x, dy = s.point.y - end.y
                if dx * dx0 + dy * dy0 < 0 { break }       // turned back: the hook starts here
                drag(s, &out); end = s.point
            }
        }
        held = []; out.append(.up(PenSample(point: end, pressure: 0, tiltX: tiltX, tiltY: tiltY)))
    }
}
