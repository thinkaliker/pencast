// PenRelay (Mac): receives Surface pen packets over UDP and replays them as a tablet pen (Wacom-style CGEvents),
// so apps like Illustrator get pressure, tilt and proximity. Packet: "x y p tiltX tiltY flags" with x,y in 0..1 of the
// Surface screen, p 0..1, tilt -1..1 (90 degrees; positive: right, towards the user), flags bit0 in-range, bit1 tip down, bit2 barrel, bit3 eraser.
// The Surface shows the Mac main display via Moonlight, letterboxed: surfaceAspect sets that mapping.
// penrelay --dry-run prints the events instead of posting them, and runs no scripts and writes no files.
import Foundation
import AppKit
import CoreGraphics
setvbuf(stdout, nil, _IOLBF, 0)
let port: UInt16 = 47555, surfaceAspect = 1.5
let src = CGEventSource(stateID: .hidSystemState)
let dev: Int64 = 7
let dryRun = CommandLine.arguments.dropFirst().contains("--dry-run")
for a in CommandLine.arguments.dropFirst() where a != "--dry-run" { print("unknown option \(a)\nusage: penrelay [--dry-run]"); exit(2) }
var penState = PenState()
// every event leaves through here, so --dry-run can never move the cursor or press a key
func post(_ e: CGEvent?, _ what: @autoclosure () -> String) {
    if dryRun { print("dry-run: " + what()) } else { e?.post(tap: .cghidEventTap) }
}
func at(_ p: CGPoint) -> String { return String(format: "%.1f,%.1f", Double(p.x), Double(p.y)) }
func screenPoint(_ nx: Double, _ ny: Double) -> CGPoint {
    return mapToDisplay(nx, ny, bounds: CGDisplayBounds(CGMainDisplayID()), surfaceAspect: surfaceAspect)
}
func prox(_ enter: Bool, _ p: CGPoint, eraser: Bool) {
    guard let e = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) else { return }
    e.type = .tabletProximity
    e.setIntegerValueField(.mouseEventSubtype, value: 2)
    e.setIntegerValueField(.tabletProximityEventVendorID, value: 0x056A)
    e.setIntegerValueField(.tabletProximityEventTabletID, value: 1)
    e.setIntegerValueField(.tabletProximityEventPointerID, value: 1)
    e.setIntegerValueField(.tabletProximityEventDeviceID, value: dev)
    e.setIntegerValueField(.tabletProximityEventSystemTabletID, value: 1)
    e.setIntegerValueField(.tabletProximityEventVendorPointerType, value: 0x0802)
    e.setIntegerValueField(.tabletProximityEventVendorPointerSerialNumber, value: 1)
    e.setIntegerValueField(.tabletProximityEventVendorUniqueID, value: 1)
    e.setIntegerValueField(.tabletProximityEventCapabilityMask, value: 0x0547)
    e.setIntegerValueField(.tabletProximityEventPointerType, value: eraser ? 3 : 1)
    e.setIntegerValueField(.tabletProximityEventEnterProximity, value: enter ? 1 : 0)
    post(e, "proximity \(enter ? "enter" : "leave") \(at(p))\(eraser ? " eraser" : "")")
}
// pen inputs from the InkStudio rail (PluginData/pen-inputs.json): what the pen is allowed to send
struct Inputs { var pressure = true, tilt = true, barrel = true, eraser = true }
var inputs = Inputs(); var inputsAt = Date.distantPast; var tiltSeen = 0.0; var capsAt = Date.distantPast
let pluginData = NSHomeDirectory() + "/Library/Application Support/Adobe/UXP/PluginsStorage/PHSP/27/External/inkstudio.photoshop/PluginData/"
func readInputs() {
    if Date().timeIntervalSince(inputsAt) < 0.5 { return }
    inputsAt = Date()
    if let d = FileManager.default.contents(atPath: pluginData + "pen-inputs.json"), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
        func b(_ k: String) -> Bool { (j[k] as? Bool) ?? true }
        inputs = Inputs(pressure: b("pressure"), tilt: b("tilt"), barrel: b("barrel"), eraser: b("eraser"))
    } else { inputs = Inputs() }
    if !dryRun && Date().timeIntervalSince(capsAt) > 5 {   // tell the rail what this pen actually sends
        capsAt = Date()
        let caps = "{\"pressure\": true, \"tilt\": \(tiltSeen > 0.02), \"rotation\": false, \"wheel\": false, \"barrel\": true, \"eraser\": true}"
        try? caps.write(toFile: pluginData + "pen-caps.json", atomically: true, encoding: .utf8)
    }
}
// per-brush pressure curve from the InkStudio Photoshop panel (PluginData/pressure-curve.json), re-read twice a second
struct Curve { var inLo = 0.0, inHi = 100.0, outLo = 0.0, outHi = 100.0, bend = 0.0 }
var curve = Curve(); var curveAt = Date.distantPast
let curvePath = NSHomeDirectory() + "/Library/Application Support/Adobe/UXP/PluginsStorage/PHSP/27/External/inkstudio.photoshop/PluginData/pressure-curve.json"
func shaped(_ p: Double) -> Double {
    if Date().timeIntervalSince(curveAt) > 0.5 {
        curveAt = Date()
        if let d = FileManager.default.contents(atPath: curvePath), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            func n(_ k: String, _ def: Double) -> Double { (j[k] as? NSNumber)?.doubleValue ?? def }
            curve = Curve(inLo: n("inLo", 0), inHi: n("inHi", 100), outLo: n("outLo", 0), outHi: n("outHi", 100), bend: n("bend", 0))
        } else { curve = Curve() }
    }
    if p <= 0 || frontIsIllustrator() { return p }
    let t = max(0, min(1, (p * 100 - curve.inLo) / max(1, curve.inHi - curve.inLo)))
    let g = pow(2, -curve.bend / 25)
    return max(0.001, (curve.outLo + (curve.outHi - curve.outLo) * pow(t, g)) / 100)
}
// optional Illustrator integration: InkStudio for Illustrator's host script (set PENRELAY_AI_HOST to its host.jsx)
let illustratorHost = ProcessInfo.processInfo.environment["PENRELAY_AI_HOST"] ?? (NSHomeDirectory() + "/inkstudio-illustrator/jsx/host.jsx")
// barrel button held = Option held: in Photoshop a tap then picks the colour under the pen (Procreate's eyedropper)
var barrel = false, optionHeld = false
func setBarrel(_ on: Bool) {
    if on == barrel { return }
    barrel = on
    if on ? frontIsIllustrator() : !optionHeld { return }   // always release an Option that was pressed, whatever is in front now
    optionHeld = on
    let e = CGEvent(keyboardEventSource: src, virtualKey: 58, keyDown: on)   // 58 = left Option
    e?.type = .flagsChanged; e?.flags = on ? .maskAlternate : CGEventFlags(rawValue: 0); post(e, "option \(on ? "down" : "up")")
}
func pen(_ t: CGEventType, _ p: CGPoint, _ pr: Double, _ tx: Double, _ ty: Double, _ down: Bool) {
    guard let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left) else { return }
    e.flags = (barrel && !frontIsIllustrator()) ? .maskAlternate : CGEventFlags(rawValue: 0)   // never inherit a modifier
    e.setIntegerValueField(.mouseEventSubtype, value: 1)
    e.setDoubleValueField(.mouseEventPressure, value: pr)
    e.setDoubleValueField(.tabletEventPointPressure, value: pr)
    e.setIntegerValueField(.tabletEventPointButtons, value: down ? 1 : 0)
    e.setIntegerValueField(.tabletEventDeviceID, value: dev)
    e.setDoubleValueField(.tabletEventTiltX, value: tx); e.setDoubleValueField(.tabletEventTiltY, value: ty)
    e.setIntegerValueField(.tabletEventPointX, value: Int64(p.x * 10)); e.setIntegerValueField(.tabletEventPointY, value: Int64(p.y * 10))
    let name = t == .leftMouseDown ? "down" : t == .leftMouseDragged ? "drag" : t == .leftMouseUp ? "up" : "hover"
    post(e, "pen \(name) \(at(p)) " + String(format: "p=%.3f tilt=%.2f,%.2f", pr, tx, ty))
}
// two-finger pan (scroll) and pinch (Option+scroll zoom at the fingers); quick 2/3-finger taps = undo/redo
var penSeen = Date.distantPast
var pinchAcc = 0.0
var tN = 0, tX = 0.0, tY = 0.0, tD = 0.0, tZoom = 0.0, tStart = Date(), tMax = 0, tMoved = 0.0
let zsrc = CGEventSource(stateID: .privateState)   // own source: the Option flag of zoom events must not leak into pan
func scroll(_ dy: Int32, _ dx: Int32, option: Bool = false, at p: CGPoint? = nil) {
    if let p = p, !option { post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left), "move \(at(p))") }
    guard let e = CGEvent(scrollWheelEvent2Source: option ? zsrc : src, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
    e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    e.flags = option ? .maskAlternate : CGEventFlags(rawValue: 0)
    if let p = p { e.location = p }
    post(e, "scroll \(dy),\(dx)")
}
// which app gets the gestures: Illustrator needs scripted zoom/undo, Photoshop uses its own Option+scroll zoom and Cmd+Z
func frontIsIllustrator() -> Bool { return NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.hasPrefix("com.adobe.illustrator") ?? false }
// smooth pinch: Illustrator's own zoom set by script, proportional to the finger spread, ~15 updates a second
let zoomLock = NSLock(); var pendingZoom = 0.0
Thread {
    while true {
        usleep(66000)
        zoomLock.lock(); let z = pendingZoom; pendingZoom = 0; zoomLock.unlock()
        if abs(z) < 0.004 { continue }
        let js = "var v=app.activeDocument.activeView; v.zoom=Math.max(0.05,Math.min(640,v.zoom*\(exp(z))));"
        if dryRun { print("dry-run: illustrator zoom \(z)"); continue }
        var err: NSDictionary?
        NSAppleScript(source: "tell application \"Adobe Illustrator\" to do javascript \"" + js + "\"")?.executeAndReturnError(&err)
    }
}.start()
// pen-up: pressure along the stroke as "position 0..1, pressure" pairs, ~48 even steps, to InkStudio (pressure -> opacity)
func sendPressure(_ log: [(CGPoint, Double)]) {
    guard log.count > 2 else { return }
    var acc = [0.0]; for i in 1..<log.count { acc.append(acc[i - 1] + hypot(Double(log[i].0.x - log[i - 1].0.x), Double(log[i].0.y - log[i - 1].0.y))) }
    let total = acc.last!; guard total > 2 else { return }
    var out: [String] = []; var j = 0; let n = 48
    for k in 0...n {
        let s = total * Double(k) / Double(n)
        while j < log.count - 2 && acc[j + 1] < s { j += 1 }
        out.append(String(format: "%.4f,%.3f", s / total, log[j].1))
    }
    let samples = out.joined(separator: ";")
    if frontIsIllustrator() { DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { aiScriptQuiet("inkPressureOpacity('" + samples + "')") } }
}
func aiScriptQuiet(_ call: String) {
    if dryRun { print("dry-run: illustrator script"); return }
    var err: NSDictionary?
    let js = "$.evalFile('" + illustratorHost + "'); " + call
    NSAppleScript(source: "tell application \"Adobe Illustrator\" to do javascript \"" + js + "\"")?.executeAndReturnError(&err)
}
func aiScript(_ call: String) {   // InkStudio's undo also removes the opacity step the rail adds after a stroke
    if dryRun { print("dry-run: illustrator \(call)"); return }
    DispatchQueue.global().async {
        var err: NSDictionary?
        let js = "$.evalFile('" + illustratorHost + "'); " + call
        NSAppleScript(source: "tell application \"Adobe Illustrator\" to do javascript \"" + js + "\"")?.executeAndReturnError(&err)
        if err != nil { key(6, .maskCommand) }
    }
}
// shortcut with real modifier presses and releases: a modifier flag left behind (Cmd!) turns every following pen stroke
// into Photoshop's Move tool, so press and release Cmd/Shift explicitly around the key
let ksrc = CGEventSource(stateID: .privateState)
func key(_ code: CGKeyCode, _ flags: CGEventFlags) {
    var mods: [(CGKeyCode, CGEventFlags)] = []
    if flags.contains(.maskCommand) { mods.append((55, .maskCommand)) }
    if flags.contains(.maskShift) { mods.append((56, .maskShift)) }
    var held = CGEventFlags(rawValue: 0)
    for (k, f) in mods { held.insert(f); let e = CGEvent(keyboardEventSource: ksrc, virtualKey: k, keyDown: true); e?.type = .flagsChanged; e?.flags = held; post(e, "modifier \(k) down") }
    for down in [true, false] { let e = CGEvent(keyboardEventSource: ksrc, virtualKey: code, keyDown: down); e?.flags = held; post(e, "key \(code) \(down ? "down" : "up")") }
    for (k, f) in mods.reversed() { held.remove(f); let e = CGEvent(keyboardEventSource: ksrc, virtualKey: k, keyDown: false); e?.type = .flagsChanged; e?.flags = held; post(e, "modifier \(k) up") }
}
func touch(_ f: TouchPacket) {
    let n = f.count, b = CGDisplayBounds(CGMainDisplayID())
    if n > 0 && tN == 0 { tStart = Date(); tMax = 0; tMoved = 0 }
    tMax = max(tMax, n)
    if penState.inRange || Date().timeIntervalSince(penSeen) < 0.4 { tN = 0; return }   // palm while drawing: ignore touch
    if (n == 1 || n == 2) && tN == n {
        let dx = (f.x - tX) * Double(b.width), dy = (f.y - tY) * Double(b.height); tMoved += abs(dx) + abs(dy)
        // positive scrolls move the content down and right, so the content follows the fingers; it goes to the window under the point
        if abs(dx) + abs(dy) > 0.5 { scroll(Int32(dy.rounded()), Int32(dx.rounded()), at: screenPoint(f.x, f.y)) }
        if n == 2 && tD > 0.02 && f.spread > 0.02 {
            tZoom += log(f.spread / tD); tMoved += abs(log(f.spread / tD)) * 400
            if frontIsIllustrator() { zoomLock.lock(); pendingZoom += log(f.spread / tD); zoomLock.unlock() }
            else {   // Photoshop: its own Zoom In / Zoom Out (Cmd+= / Cmd+-) per step of finger spread
                pinchAcc += log(f.spread / tD)
                let step = 0.16
                while pinchAcc >= step { key(24, .maskCommand); pinchAcc -= step }    // 24 = '=' : zoom in
                while pinchAcc <= -step { key(27, .maskCommand); pinchAcc += step }   // 27 = '-' : zoom out
            }
        }
    }
    if n != tN { tZoom = 0; pinchAcc = 0 }
    if n == 0 && tN > 0 {
        let ms = Date().timeIntervalSince(tStart) * 1000
        if ms < 300 && tMoved < 25 { if tMax == 2 { if frontIsIllustrator() { aiScript("inkUndo()") } else { key(6, .maskCommand) } } else if tMax == 3 { key(6, [.maskCommand, .maskShift]) } }   // 6 = Z
    }
    tN = n; tX = f.x; tY = f.y; tD = f.spread
}
var strokeLog: [(CGPoint, Double)] = []
func perform(_ actions: [PenAction]) {
    for a in actions {
        switch a {
        case .barrel(let on): setBarrel(on)
        case .proximity(let enter, let p, let eraser): prox(enter, p, eraser: eraser)
        case .down(let s): strokeLog = [(s.point, s.pressure)]; pen(.leftMouseDown, s.point, s.pressure, s.tiltX, s.tiltY, true)
        case .drag(let s): pen(.leftMouseDragged, s.point, s.pressure, s.tiltX, s.tiltY, true); strokeLog.append((s.point, s.pressure))
        case .up(let s): pen(.leftMouseUp, s.point, 0, s.tiltX, s.tiltY, false); sendPressure(strokeLog)
        case .hover(let s): pen(.mouseMoved, s.point, 0, s.tiltX, s.tiltY, false)
        }
    }
}
func handle(_ packet: PenPacket) {
    readInputs()
    var f = packet
    tiltSeen = max(tiltSeen, abs(f.tiltX), abs(f.tiltY))
    if !inputs.tilt { f.tiltX = 0; f.tiltY = 0 }
    if !inputs.barrel { f.flags &= ~4 }
    if !inputs.eraser { f.flags &= ~8 }
    let pr = (inputs.pressure || frontIsIllustrator()) ? shaped(f.pressure) : (f.pressure > 0 ? 1.0 : 0)
    let tilt = appTilt(x: f.tiltX, y: f.tiltY)
    perform(penState.handle(at: screenPoint(f.x, f.y), pressure: pr, tiltX: tilt.x, tiltY: tilt.y, flags: f.flags))
    if penState.inRange { penSeen = Date() }
}
// listen on one address of this Mac and accept packets from one tablet: whoever gets a packet in here controls the mouse
func fail(_ why: String) -> Never { print("penrelay: " + why); exit(1) }
func setting(_ name: String) -> (text: String, addr: in_addr_t) {
    let text = ProcessInfo.processInfo.environment[name] ?? ""
    guard let a = hostAddress(text) else { fail("\(name) must be a single IPv4 address, not \"\(text)\" (see mac/penrelay.conf.example)") }
    return (text, a)
}
func setting<T: LosslessStringConvertible & Comparable>(_ name: String, _ standard: T, _ range: ClosedRange<T>) -> T {
    let text = ProcessInfo.processInfo.environment[name]
    guard let v = numberSetting(text, standard, range) else {
        fail("\(name) must be a \(T.self == Int.self ? "whole " : "")number from \(range.lowerBound) to \(range.upperBound), not \"\(text ?? "")\"")
    }
    return v
}
let timeoutMs = setting("PENRELAY_TIMEOUT_MS", 500, 50...10_000)
let standard = StrokeFilter()
penState.filter = StrokeFilter(smoothing: setting("PENRELAY_SMOOTHING", standard.smoothing, 0...0.9), hold: setting("PENRELAY_HOLD", standard.hold, 0...10),
                               startZone: setting("PENRELAY_START_ZONE", standard.startZone, 0...20), minMove: setting("PENRELAY_MIN_MOVE", standard.minMove, 0...5))
let listen = setting("PENRELAY_BIND"), tablet = setting("PENRELAY_ALLOW")
let fd = socket(AF_INET, SOCK_DGRAM, 0)
if fd < 0 { fail("cannot open a socket: \(String(cString: strerror(errno)))") }
var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = listen.addr
let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
if bound != 0 {
    let e = errno
    let hint = e == EADDRNOTAVAIL ? " (this Mac does not have that address now; is Tailscale up?)" : e == EADDRINUSE ? " (is penrelay already running?)" : ""
    fail("cannot listen on \(listen.text) udp \(port): \(String(cString: strerror(e)))\(hint)")
}
let filter = penState.filter
print("stroke filter: smoothing \(filter.smoothing), hold \(filter.hold), start zone \(filter.startZone), minimum move \(filter.minMove)")
print("PenRelay listening on \(listen.text) udp \(port) for \(tablet.text)\(dryRun ? " (dry run)" : "")")
var refused = 0, malformed = 0, n = 0
var buf = [UInt8](repeating: 0, count: 512)
var lastPen = DispatchTime.now().uptimeNanoseconds
func receive() {
    var from = sockaddr_in(), fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let r = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, MSG_DONTWAIT, $0, &fromLen) } }
    if r < 0 {
        let e = errno
        if e == EAGAIN || e == EINTR { return }
        stop(1, "cannot receive: \(String(cString: strerror(e)))")
    }
    if from.sin_addr.s_addr != tablet.addr {
        refused += 1
        if refused % 500 == 1 { print("refused \(refused) packets, latest from \(String(cString: inet_ntoa(from.sin_addr))): not PENRELAY_ALLOW") }
        return
    }
    switch parsePacket(buf[0..<r]) {
    case .pen(let p)?: lastPen = DispatchTime.now().uptimeNanoseconds; handle(p)
    case .touch(let t)?: touch(t)
    case nil:
        malformed += 1
        if malformed % 500 == 1 { print("ignored \(malformed) malformed packets, latest \(r) bytes") }
        return
    }
    n += 1
    if n % 500 == 1 { print("packets \(n)") }
}
// never exit with the mouse button or Option held
func stop(_ code: Int32, _ why: String) -> Never {
    perform(penState.release())
    print("penrelay: " + why)
    usleep(50_000)   // let the window server take the last events
    exit(code)
}
// a signal handler may do very little, so it only wakes the loop through a pipe
var stopPipe: [Int32] = [0, 0]
if pipe(&stopPipe) != 0 { fail("cannot open a pipe: \(String(cString: strerror(errno)))") }
let stopWriter = stopPipe[1]
for s in [SIGINT, SIGTERM] { signal(s) { _ in var b: UInt8 = 0; _ = write(stopWriter, &b, 1) } }
while true {
    // Only pen packets count as signs of life. Without them the pen is lifted, or a lost connection would leave the
    // mouse button and Option held.
    func silentMs() -> Int { return Int((DispatchTime.now().uptimeNanoseconds - lastPen) / 1_000_000) }
    var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: stopPipe[0], events: Int16(POLLIN), revents: 0)]
    let ready = poll(&fds, 2, penState.inRange ? Int32(max(0, timeoutMs - silentMs())) : -1), e = errno
    if ready < 0 && e != EINTR { stop(1, "cannot wait for packets: \(String(cString: strerror(e)))") }
    if fds[1].revents != 0 { stop(0, "stopped") }
    if fds[0].revents != 0 { receive() }
    if penState.inRange && silentMs() >= timeoutMs {
        print("no pen packets for \(timeoutMs) ms: lifting the pen")
        perform(penState.release())
    }
}
