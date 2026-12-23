// glint-iossim — drives iOS Simulator HID input via private CoreSimulator
// / SimulatorKit. Invoked as a child process by IosSimBackend.
//
// Action commands: tap / long-press / swipe / button / type.
// Diagnostic commands: list / dump-protocols / dump-classes /
// dump-class-methods / dump-ports / dump-port-protocol / probe-button.
//
// Exits 0 on success, 1 on error with a one-line message on stderr.

import Foundation

/// Exits when the glint that started this process is gone, so no command outlives its parent.
let parentWatch: DispatchSourceTimer? = {
    let parent = getppid()
    guard parent > 1 else { return nil }
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
    timer.schedule(deadline: .now() + 2, repeating: 2)
    timer.setEventHandler { if getppid() != parent { exit(0) } }
    timer.resume()
    return timer
}()

/// SimulatorKit's IndigoHIDButton enum case → integer code passed to
/// IndigoHIDMessageForButton. Codes empirically calibrated for Xcode 26;
/// per-release updates land in source-of-truth §13.
enum SimButton: String, CaseIterable {
    case home, lock, side, siri

    /// HID Consumer-page usage `dtuhidd` takes for this button (Menu, Power, Power, Voice Command).
    var consumerUsage: UInt64 {
        switch self {
        case .home: return 0x40
        case .lock, .side: return 0x30
        case .siri: return 0xCF
        }
    }

    /// Consumer usage for the raw Indigo codes glint sends through probe-button (0 home, 1 lock).
    static func consumerUsage(probeCode: Int32) -> UInt64? {
        switch probeCode {
        case 0: return 0x40
        case 1: return 0x30
        default: return nil
        }
    }

    var code: Int32 {
        switch self {
        case .home: return 1
        case .lock: return 2
        case .side: return 4
        case .siri: return 5
        }
    }
}

/// Bumped whenever a command's arguments or output change; glint checks it before driving the bridge.
let bridgeProtocol = 2

var args = CommandLine.arguments
if args.count >= 3, args[1] == "--hid" {
    guard let mode = HidMode(rawValue: args[2]) else {
        FileHandle.standardError.write(Data("--hid must be one of \(HidMode.allCases.map(\.rawValue).joined(separator: "|"))\n".utf8))
        exit(2)
    }
    SimDeviceProxy.hidMode = mode
    args.removeSubrange(1...2)
}
if args.count < 2 {
    print("usage: glint-iossim [--hid auto|dtuhid|indigo] <version|list|hid|dump-*|tap|taps|long-press|swipe|button|probe-button|type|key> ...")
    exit(2)
}

/// Why `auto` fell back to Indigo, when it did.
func fallbackNote() -> String {
    SimDeviceProxy.fallbackReason.map { " (dtuhid unavailable: \($0))" } ?? ""
}

/// Names the transport a command used.
func viaNote(_ name: String) -> String {
    " via \(name)\(fallbackNote())"
}

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

let command = args[1]

do {
    switch command {
    case "version":
        print("glint-iossim \(bridgeProtocol)")
    case "list":
        for d in try SimBridge.bootedDevices() {
            print("\(d.udid)\t\(d.name)")
        }

    case "dump-protocols":
        try SimBridge.ensureLoaded()
        SimBridge.dumpProtocols(matching: [
            "SimDeviceIO", "Indigo", "HID", "Touch", "Pointer", "Consume", "Port",
        ])

    case "dump-classes":
        try SimBridge.ensureLoaded()
        SimBridge.dumpClasses(matching: [
            "Indigo", "SimDeviceIO", "SimDeviceLegacy", "HID", "Touch", "Pointer", "Digitizer",
        ])

    case "dump-class-methods":
        guard args.count == 3 else { die("usage: glint-iossim dump-class-methods <class>") }
        try SimBridge.ensureLoaded()
        guard let cls = NSClassFromString(args[2]) else {
            die("class '\(args[2])' not found (CoreSimulator/SimulatorKit loaded?)")
        }
        SimBridge.dumpAllMethods(of: cls)

    case "dump-ports":
        guard args.count == 3 else { die("usage: glint-iossim dump-ports <UDID>") }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        guard let io = (proxy.device as? NSObject)?.value(forKey: "io") as AnyObject?
        else { die("device.io returned nil") }
        guard let ports = (io as? NSObject)?.value(forKey: "ioPorts") as? [AnyObject]
        else { die("device.io.ioPorts returned nil") }
        print("## \(ports.count) ports ##\n")
        for (i, p) in ports.enumerated() {
            print("--- port[\(i)] ---")
            print("class = \(type(of: p))")
            // Both old and new builds expose one of these keys.
            for sel in ["descriptor", "port", "deviceIO", "ioDescriptor", "descriptorType"] {
                if let v = (p as? NSObject)?.value(forKey: sel) {
                    print("  \(sel) = \(v)")
                }
            }
        }

    case "dump-port-protocol":
        // ROCK proxies don't carry method tables directly; the protocols
        // they impersonate do.
        guard args.count == 4 else {
            die("usage: glint-iossim dump-port-protocol <UDID> <port-index>")
        }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        guard let portIndex = Int(args[3]) else { die("port-index must be int") }
        guard let io = (proxy.device as? NSObject)?.value(forKey: "io") as AnyObject?,
              let ports = (io as? NSObject)?.value(forKey: "ioPorts") as? [AnyObject],
              portIndex < ports.count
        else { die("invalid port index") }
        let p = ports[portIndex]
        let cls: AnyClass = object_getClass(p)!
        print("class chain:")
        var c: AnyClass? = cls
        while let cur = c {
            print("  \(NSStringFromClass(cur))")
            c = class_getSuperclass(cur)
            if c == NSObject.self { print("  NSObject"); break }
        }
        for sel in ["protocols", "interfaces", "impersonatedProtocols", "remoteProtocols"] {
            guard let v = (p as? NSObject)?.value(forKey: sel) else { continue }
            print("\n\(sel) = \(v)")
            guard let arr = v as? [AnyObject] else { continue }
            for proto in arr {
                guard let p = proto as? Protocol else { continue }
                let name = String(cString: protocol_getName(p))
                print("\n## adopted protocol \(name) ##")
                for (req, inst) in [(true, true), (false, true)] {
                    var mcount: UInt32 = 0
                    guard let methods = protocol_copyMethodDescriptionList(
                        p, req, inst, &mcount,
                    ) else { continue }
                    let prefix = inst ? "-" : "+"
                    let tag = req ? "@required" : "@optional"
                    for j in 0..<Int(mcount) {
                        let m = methods[j]
                        let selName = m.name.map { NSStringFromSelector($0) } ?? "<?>"
                        let types = m.types.map { String(cString: $0) } ?? "<?>"
                        print("  \(tag) \(prefix)[\(selName)]  types=\(types)")
                    }
                    free(methods)
                }
            }
        }

    case "tap":
        guard args.count == 7 else {
            die("usage: glint-iossim tap <UDID> <dev_w> <dev_h> <x> <y>")
        }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        let p = try _Point.parse(dwStr: args[3], dhStr: args[4], xStr: args[5], yStr: args[6])
        let via = try proxy.tap(x: p.x, y: p.y, deviceLogicalSize: p.size)
        print("OK tap \(args[2]) (\(p.x),\(p.y)) of (\(p.size.width)x\(p.size.height))\(viaNote(via))")

    case "taps":
        // Several taps from one process: glint's tap sequence (PIN pads, keypads).
        guard args.count >= 8, (args.count - 6) % 2 == 0,
            let dw = Double(args[3]), let dh = Double(args[4]),
            let intervalMs = Int(args[5]), intervalMs >= 0, intervalMs <= 2000
        else {
            die("usage: glint-iossim taps <UDID> <dev_w> <dev_h> <interval_ms 0-2000> <x1> <y1> [<x2> <y2> …]")
        }
        var points: [CGPoint] = []
        var i = 6
        while i < args.count {
            guard let x = Double(args[i]), let y = Double(args[i + 1]) else {
                die("taps: point \((i - 6) / 2 + 1) is not a number pair")
            }
            points.append(CGPoint(x: x, y: y))
            i += 2
        }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        let via = try proxy.taps(points, deviceLogicalSize: CGSize(width: dw, height: dh), intervalMs: intervalMs)
        print("OK taps \(args[2]) \(points.count) points\(viaNote(via))")

    case "long-press":
        guard args.count == 8 else {
            die("usage: glint-iossim long-press <UDID> <dev_w> <dev_h> <x> <y> <duration_ms>")
        }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        let p = try _Point.parse(dwStr: args[3], dhStr: args[4], xStr: args[5], yStr: args[6])
        guard let dur = Int(args[7]), dur > 0 else { die("duration_ms must be positive") }
        let via = try proxy.longPress(x: p.x, y: p.y, deviceLogicalSize: p.size, durationMs: dur)
        print("OK long-press \(args[2]) (\(p.x),\(p.y)) hold=\(dur)ms\(viaNote(via))")

    case "swipe":
        guard args.count == 10 || args.count == 11 else {
            die("usage: glint-iossim swipe <UDID> <dev_w> <dev_h> <x1> <y1> <x2> <y2> <duration_ms> [hold_ms 0-2000]")
        }
        var holdMs = 0
        if args.count == 11 {
            guard let h = Int(args[10]), h >= 0, h <= 2000 else { die("hold_ms must be an integer 0-2000") }
            holdMs = h
        }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        let size = try _Point.parseSize(args[3], args[4])
        guard let x1 = Double(args[5]), let y1 = Double(args[6]),
              let x2 = Double(args[7]), let y2 = Double(args[8]),
              let dur = Int(args[9]), dur > 0 else {
            die("x1/y1/x2/y2/duration_ms must be valid numbers")
        }
        let via = try proxy.swipe(
            from: CGPoint(x: x1, y: y1),
            to: CGPoint(x: x2, y: y2),
            deviceLogicalSize: size,
            durationMs: dur,
            holdMs: holdMs,
        )
        print("OK swipe \(args[2]) (\(x1),\(y1)) -> (\(x2),\(y2)) dur=\(dur)ms\(viaNote(via))")

    case "button":
        guard args.count == 4 else {
            die("usage: glint-iossim button <UDID> <\(SimButton.allCases.map(\.rawValue).joined(separator: "|"))>")
        }
        guard let button = SimButton(rawValue: args[3]) else {
            die("unknown button: \(args[3])")
        }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        let via = try proxy.pressButton(button.code, usage: button.consumerUsage)
        print("OK button \(args[2]) \(button.rawValue)\(viaNote(via))")

    case "probe-button":
        // Calibration helper: fire IndigoHIDMessageForButton with a raw
        // int. Used to identify per-Xcode-release button codes.
        guard args.count == 4, let code = Int32(args[3]) else {
            die("usage: glint-iossim probe-button <UDID> <int-code>")
        }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        let via = try proxy.pressButton(code, usage: SimButton.consumerUsage(probeCode: code))
        print("OK probe-button \(args[2]) code=\(code)\(viaNote(via))")

    case "type":
        // Optional per-key gap for fields whose formatter needs longer than the default.
        guard args.count == 4 || args.count == 5 else {
            die("usage: glint-iossim type <UDID> <text> [gapMs 0-1000]")
        }
        var gap = SimDeviceProxy.interKeyGap
        if args.count == 5 {
            guard let ms = Int(args[4]), ms >= 0, ms <= 1000 else {
                die("gapMs must be an integer 0-1000")
            }
            gap = Double(ms) / 1000
        }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        let via = try proxy.typeText(args[3], gapSeconds: gap)
        print("OK type \(args[2]) \(args[3].count) chars\(viaNote(via))")

    case "key":
        // Press one HID usage N times, holding a modifier mask (bit i = usage 0xE0+i).
        guard args.count == 6,
            let usage = Int32(args[3]),
            let count = Int(args[4]), count >= 1, count <= 500,
            let mask = Int(args[5]), mask >= 0, mask <= 15
        else {
            die("usage: glint-iossim key <UDID> <hid-usage> <count 1-500> <modifier-mask 0-15>")
        }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        let via = try proxy.pressKey(usage: usage, count: count, modifierMask: mask)
        print("OK key \(args[2]) usage=\(usage) x\(count) mods=\(mask)\(viaNote(via))")

    case "hid":
        // Opens the transport touch and keys would use now, and names it.
        guard args.count == 3 else { die("usage: glint-iossim [--hid auto|dtuhid|indigo] hid <UDID>") }
        let proxy = try SimBridge.requireBootedDevice(udid: args[2])
        let input = try proxy.input()
        input.finish()
        print("hid \(input.name) coresimulator \(DtuHidConnection.loadedCoreSimulatorVersion ?? "unknown")\(fallbackNote())")

    case "frames":
        // Extract distinct frames from a recorded video via AVFoundation.
        guard args.count == 7,
            let everyMs = Int(args[4]), everyMs >= 16, everyMs <= 1000,
            let maxFrames = Int(args[5]), maxFrames >= 1, maxFrames <= 60,
            let distinct = Int(args[6]), distinct == 0 || distinct == 1
        else {
            die("usage: glint-iossim frames <video> <outDir> <everyMs 16-1000> <maxFrames 1-60> <distinct 0|1>")
        }
        try FrameSampler.run(FrameSampler.Options(
            video: URL(fileURLWithPath: args[2]),
            outDir: URL(fileURLWithPath: args[3]),
            everyMs: everyMs,
            maxFrames: maxFrames,
            distinctOnly: distinct == 1,
        ))

    case "overlay-touches":
        // Draw glint's touches onto a recording, for people watching it.
        guard args.count == 5 else { die("usage: glint-iossim overlay-touches <video> <touches.json> <out.mp4>") }
        try TouchOverlay.run(
            video: URL(fileURLWithPath: args[2]),
            touches: URL(fileURLWithPath: args[3]),
            out: URL(fileURLWithPath: args[4]))

    case "clip":
        // Render one flow's clip from its raw recordings and a plan of what to keep.
        guard args.count == 4 else { die("usage: glint-iossim clip <plan.json> <out.mp4>") }
        try ClipRender.run(plan: URL(fileURLWithPath: args[2]), out: URL(fileURLWithPath: args[3]))

    case "ax-snapshot":
        // Read the iOS Simulator window's accessibility tree via macOS AXUIElement.
        // Works because the Simulator renders as a standard macOS window whose
        // AX hierarchy exposes native iOS elements (alerts, sheets, pickers, etc.).
        // Requires the standard macOS accessibility permission.
        guard args.count == 3 else { die("usage: glint-iossim ax-snapshot <UDID>") }
        let targetUdid = args[2].uppercased()
        guard let snapshot = AxBridge.snapshot(forSimulatorUdid: targetUdid) else {
            die("ax-snapshot: Simulator window not found for UDID \(targetUdid). "
                + "Is the device booted and is the Simulator app running?")
        }
        print(snapshot)

    default:
        die("unknown command: \(command)")
    }
} catch {
    die("\(command) failed: \(error.localizedDescription)")
}

/// Parses positional dev_w / dev_h / x / y CLI args into a typed pair.
struct _Point {
    let x: Double
    let y: Double
    let size: CGSize

    static func parse(
        dwStr: String, dhStr: String, xStr: String, yStr: String,
    ) throws -> _Point {
        let size = try parseSize(dwStr, dhStr)
        guard let x = Double(xStr), let y = Double(yStr) else {
            throw SimError(message: "x/y must be numbers")
        }
        return _Point(x: x, y: y, size: size)
    }

    static func parseSize(_ dwStr: String, _ dhStr: String) throws -> CGSize {
        guard let dw = Double(dwStr), let dh = Double(dhStr), dw > 0, dh > 0 else {
            throw SimError(message: "dev_w/dev_h must be positive numbers")
        }
        return CGSize(width: dw, height: dh)
    }
}
