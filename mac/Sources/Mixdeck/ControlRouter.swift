import Foundation

/// Parameter paths shared by the control API, OSC, MIDI and shortcuts
/// (spec/features/control-and-recording.md §3).
enum ControlValue: Equatable {
    case number(Double)
    case string(String)

    var double: Double? { if case .number(let d) = self { return d }; return nil }
    var bool: Bool { (double ?? 0) > 0.5 }

    /// Text form used by the API: numbers with one decimal (integers for booleans), strings quoted.
    func text(boolean: Bool) -> String {
        switch self {
        case .number(let d): return boolean ? (d > 0.5 ? "1" : "0") : String(format: "%.1f", d)
        case .string(let s): return "\"" + s.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
    }

    /// Parses `-6`, `1`, `true`, `"text"`.
    static func parse(_ raw: String) -> ControlValue? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t.count >= 2, t.hasPrefix("\""), t.hasSuffix("\"") {
            return .string(String(t.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\""))
        }
        switch t.lowercased() {
        case "true", "on": return .number(1)
        case "false", "off": return .number(0)
        default: break
        }
        if let d = Double(t) { return .number(d) }
        return nil
    }
}

struct ControlError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

/// A parsed path, e.g. `Strip[0].Comp.Ratio` -> scope strip, index 0, key "comp.ratio".
struct ControlPath: Hashable {
    /// `.bus` is written `Output[i]` (older `Bus[i]` paths are still accepted).
    enum Scope: String { case strip, bus = "output", recorder, scene, balance }
    let scope: Scope
    let index: Int?
    let key: String          // lower-case, may itself contain "[n]" (recorder arms)

    var canonical: String {
        let head: String
        switch scope {
        case .strip: head = "Strip[\(index ?? 0)]"
        case .bus: head = "Output[\(index ?? 0)]"
        case .recorder: head = "Recorder"
        case .scene: head = "Scene"
        case .balance: head = "Balance"
        }
        return head + "." + ControlRouter.displayKey(key)
    }

    static func parse(_ raw: String) throws -> ControlPath {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard let dot = s.firstIndex(of: ".") else { throw ControlError("bad path '\(s)'") }
        var head = s[..<dot].lowercased()
        let key = s[s.index(after: dot)...].lowercased().replacingOccurrences(of: " ", with: "")
        var index: Int?
        if let open = head.firstIndex(of: "["), head.hasSuffix("]") {
            guard let n = Int(head[head.index(after: open)..<head.index(before: head.endIndex)]) else { throw ControlError("bad index in '\(s)'") }
            index = n
            head = String(head[..<open])
        }
        if head == "bus" { head = "output" }
        guard let scope = Scope(rawValue: head) else { throw ControlError("unknown object '\(head)'") }
        if (scope == .strip || scope == .bus) && index == nil { throw ControlError("'\(head)' needs an index, e.g. \(head.capitalized)[0]") }
        guard !key.isEmpty else { throw ControlError("bad path '\(s)'") }
        return ControlPath(scope: scope, index: index, key: legacyKeys[key] ?? key.replacingOccurrences(of: "armbus[", with: "armoutput["))
    }

    /// Paths saved by earlier versions (MIDI mappings, shortcuts, scripts) keep working.
    private static let legacyKeys = ["a1": "out1", "a2": "out2", "a3": "out3", "b1": "mic1", "b2": "mic2", "b3": "mic3"]

    /// Rewrites a stored path in the current form; returns it unchanged if it does not parse.
    static func modernized(_ raw: String) -> String {
        guard let p = try? parse(raw) else { return raw }
        return p.canonical
    }

    /// OSC address -> path: `/strip/0/comp/ratio` -> `strip[0].comp.ratio`.
    static func fromOSC(_ address: String) throws -> ControlPath {
        var parts: [String] = []
        for seg in address.split(separator: "/") {
            if let n = Int(seg), let last = parts.popLast() { parts.append("\(last)[\(n)]") } else { parts.append(String(seg)) }
        }
        return try parse(parts.joined(separator: "."))
    }
}

enum ParamKind {
    case bool
    case number(ClosedRange<Double>, gain: Bool)
    case string
}

@MainActor
struct ControlRouter {
    unowned let model: MixerModel

    // MARK: Tables

    private struct StripParam {
        let kind: ParamKind
        let get: (StripSetting) -> Double
        let set: (inout StripSetting, Double) -> Void
    }

    private static func b(_ kp: WritableKeyPath<StripSetting, Bool>) -> StripParam {
        StripParam(kind: .bool, get: { $0[keyPath: kp] ? 1 : 0 }, set: { $0[keyPath: kp] = $1 > 0.5 })
    }
    private static func n(_ kp: WritableKeyPath<StripSetting, Float>, _ r: ClosedRange<Double>, gain: Bool = false) -> StripParam {
        StripParam(kind: .number(r, gain: gain), get: { Double($0[keyPath: kp]) },
                   set: { $0[keyPath: kp] = Float(min(max($1, r.lowerBound), r.upperBound)) })
    }
    private static func assign(_ i: Int) -> StripParam {
        StripParam(kind: .bool, get: { $0.assign[i] ? 1 : 0 }, set: { $0.assign[i] = $1 > 0.5 })
    }

    private static let stripParams: [String: StripParam] = [
        "gain": n(\.gainDB, -60...12, gain: true),
        "pan": n(\.pan, -1...1),
        "mono": b(\.mono), "mute": b(\.mute), "solo": b(\.solo),
        "out1": assign(0), "out2": assign(1), "out3": assign(2), "mic1": assign(3), "mic2": assign(4), "mic3": assign(5),
        "denoiser": b(\.fx.denoiseOn), "gate": b(\.fx.gateOn), "eq": b(\.fx.eq3On), "peq": b(\.fx.peqOn),
        "comp": b(\.fx.compOn), "limiter": b(\.fx.limiterOn),
        "denoiser.amount": n(\.fx.denoiseAmount, 0...1),
        "gate.threshold": n(\.fx.gateThresholdDB, -80...0),
        "eq.low": n(\.fx.eqLowDB, -12...12), "eq.mid": n(\.fx.eqMidDB, -12...12), "eq.high": n(\.fx.eqHighDB, -12...12),
        "comp.threshold": n(\.fx.compThresholdDB, -60...0),
        "comp.ratio": n(\.fx.compRatio, 1...20),
        "comp.makeup": n(\.fx.compMakeupDB, -12...24),
        "limiter.ceiling": n(\.fx.limiterCeilingDB, -24...0),
        "loop": b(\.loop),
        "balance": b(\.balanceSelected),
    ]

    private struct BusParam {
        let kind: ParamKind
        let get: (BusSetting) -> Double
        let set: (inout BusSetting, Double) -> Void
    }
    private static let busParams: [String: BusParam] = [
        "gain": BusParam(kind: .number(-60...12, gain: true), get: { Double($0.gainDB) }, set: { $0.gainDB = Float(min(max($1, -60), 12)) }),
        "mute": BusParam(kind: .bool, get: { $0.mute ? 1 : 0 }, set: { $0.mute = $1 > 0.5 }),
        "mono": BusParam(kind: .bool, get: { $0.fx.monoOut ? 1 : 0 }, set: { $0.fx.monoOut = $1 > 0.5 }),
        "peq": BusParam(kind: .bool, get: { $0.fx.peqOn ? 1 : 0 }, set: { $0.fx.peqOn = $1 > 0.5 }),
        "limiter": BusParam(kind: .bool, get: { $0.fx.limiterOn ? 1 : 0 }, set: { $0.fx.limiterOn = $1 > 0.5 }),
    ]

    /// Display form of a key: "comp.ratio" -> "Comp.Ratio", "armstrip[2]" -> "ArmStrip[2]".
    nonisolated static func displayKey(_ key: String) -> String {
        let special = ["eq": "EQ", "peq": "PEQ", "armstrip": "ArmStrip", "armoutput": "ArmOutput"]
        return key.split(separator: ".").map { part -> String in
            var p = String(part), suffix = ""
            if let i = p.firstIndex(of: "[") { suffix = String(p[i...]); p = String(p[..<i]) }
            return (special[p] ?? p.prefix(1).uppercased() + p.dropFirst()) + suffix
        }.joined(separator: ".")
    }

    /// Every path for pickers (MIDI learn, shortcuts), for the strips that exist now.
    static func allPaths(stripCount: Int) -> [String] {
        var out: [String] = []
        let order = ["gain", "pan", "mute", "solo", "mono", "out1", "out2", "out3", "mic1", "mic2", "mic3",
                     "denoiser", "gate", "eq", "peq", "comp", "limiter",
                     "denoiser.amount", "gate.threshold", "eq.low", "eq.mid", "eq.high",
                     "comp.threshold", "comp.ratio", "comp.makeup", "limiter.ceiling", "play", "loop", "balance", "trim"]
        for i in 0..<stripCount { for k in order { out.append("Strip[\(i)].\(displayKey(k))") } }
        for i in 0..<6 { for k in ["gain", "mute", "mono", "peq", "limiter"] { out.append("Output[\(i)].\(displayKey(k))") } }
        out += ["Recorder.Record", "Recorder.Pause", "Balance.Run", "Balance.Auto", "Balance.Target", "Balance.Gate",
                "Balance.Range", "Balance.Speed"]
        out += (0..<stripCount).map { "Recorder.ArmStrip[\($0)]" } + (0..<6).map { "Recorder.ArmOutput[\($0)]" }
        return out
    }

    func kind(_ p: ControlPath) throws -> ParamKind {
        switch p.scope {
        case .strip:
            if p.key == "play" { return .bool }
            if p.key == "label" { return .string }
            if p.key == "trim" { return .number(-24...24, gain: false) }
            if p.key == "autogain" { return .number(-24...24, gain: false) }
            if p.key.hasPrefix("insert[") { return .string }
            guard let sp = Self.stripParams[p.key] else { throw ControlError("unknown strip parameter '\(p.key)'") }
            return sp.kind
        case .bus:
            guard let bp = Self.busParams[p.key] else { throw ControlError("unknown output parameter '\(p.key)'") }
            return bp.kind
        case .recorder:
            if ["record", "pause"].contains(p.key) || armIndex(p.key) != nil { return .bool }
            throw ControlError("unknown recorder parameter '\(p.key)'")
        case .scene:
            if ["load", "save"].contains(p.key) { return .string }
            throw ControlError("unknown scene parameter '\(p.key)'")
        case .balance:
            switch p.key {
            case "run", "auto": return .bool
            case "target": return .number(-30 ... -12, gain: false)
            case "gate": return .number(-70 ... -20, gain: false)
            case "range": return .number(3...24, gain: false)
            case "speed": return .number(0...2, gain: false)
            default: throw ControlError("unknown balance parameter '\(p.key)'")
            }
        }
    }

    private func armIndex(_ key: String) -> (bus: Bool, index: Int)? {
        for (prefix, bus) in [("armstrip[", false), ("armoutput[", true)] where key.hasPrefix(prefix) && key.hasSuffix("]") {
            if let n = Int(key.dropFirst(prefix.count).dropLast()) { return (bus, n) }
        }
        return nil
    }

    private func strip(_ p: ControlPath) throws -> StripSetting {
        guard let i = p.index, model.settings.strips.indices.contains(i) else { throw ControlError("no strip \(p.index ?? -1)") }
        return model.settings.strips[i]
    }
    private func busIndex(_ p: ControlPath) throws -> Int {
        guard let i = p.index, (0..<6).contains(i) else { throw ControlError("no output \(p.index ?? -1)") }
        return i
    }

    // MARK: Get / set

    func get(_ p: ControlPath) throws -> ControlValue {
        switch p.scope {
        case .strip:
            let s = try strip(p)
            if p.key == "label" { return .string(s.name) }
            if p.key == "play" { return .number(model.isPlaying(s.id) ? 1 : 0) }
            if p.key == "trim" { return .number(Double(s.trimDB)) }
            if p.key == "autogain" {
                guard let i = model.index(s.id) else { return .number(0) }
                return .number(Double(model.stripAuto[i].gainDB))
            }
            if p.key.hasPrefix("insert["), p.key.hasSuffix("]"), let k = Int(p.key.dropFirst(7).dropLast()) {
                guard s.inserts.indices.contains(k) else { return .string("empty") }
                return .string(model.insertDescription(s.inserts[k]))
            }
            guard let sp = Self.stripParams[p.key] else { throw ControlError("unknown strip parameter '\(p.key)'") }
            return .number(sp.get(s))
        case .bus:
            let i = try busIndex(p)
            guard let bp = Self.busParams[p.key] else { throw ControlError("unknown output parameter '\(p.key)'") }
            return .number(bp.get(model.settings.buses[i]))
        case .recorder:
            let r = model.recorderState
            if p.key == "record" { return .number(r == .recording || r == .paused ? 1 : 0) }
            if p.key == "pause" { return .number(r == .paused ? 1 : 0) }
            if let a = armIndex(p.key) {
                let arms = a.bus ? model.settings.recorder.armBuses : model.settings.recorder.armStrips
                guard arms.indices.contains(a.index) else { throw ControlError("no such arm index") }
                return .number(arms[a.index] ? 1 : 0)
            }
            throw ControlError("unknown recorder parameter '\(p.key)'")
        case .scene:
            throw ControlError("Scene.\(Self.displayKey(p.key)) can only be set")
        case .balance:
            let a = model.settings.autoLevel
            switch p.key {
            case "auto": return .number(a.on ? 1 : 0)
            case "target": return .number(Double(a.targetLUFS))
            case "gate": return .number(Double(a.gateLUFS))
            case "range": return .number(Double(a.rangeDB))
            case "speed": return .number(Double(a.speed))
            default: return .number(model.balanceState.isMeasuring ? 1 : 0)
            }
        }
    }

    func set(_ p: ControlPath, _ v: ControlValue) throws {
        let k = try kind(p)
        switch k {
        case .string: guard case .string = v else { throw ControlError("\(p.canonical) needs a quoted string") }
        case .bool, .number: guard v.double != nil else { throw ControlError("\(p.canonical) needs a number") }
        }
        switch p.scope {
        case .strip:
            let s = try strip(p)
            if p.key == "label", case .string(let name) = v { model.update(s.id) { $0.name = name }; return }
            if p.key == "trim", let d = v.double { model.setTrim(s.id, Float(d)); return }
            if p.key.hasPrefix("insert[") || p.key == "autogain" { throw ControlError("\(p.canonical) is read-only") }
            if p.key == "play" {
                guard case .file = s.source else { throw ControlError("strip \(p.index!) is not a file player") }
                v.bool ? model.play(s.id) : model.pause(s.id)
                return
            }
            guard let sp = Self.stripParams[p.key], let d = v.double else { return }
            model.update(s.id) { sp.set(&$0, d) }
            if p.key == "loop" { model.syncLoop(s.id) }
        case .bus:
            let i = try busIndex(p)
            guard let bp = Self.busParams[p.key], let d = v.double else { return }
            model.updateBus(i) { bp.set(&$0, d) }
        case .recorder:
            if p.key == "record" { v.bool ? model.recordOrResume() : model.stopRecording(); return }
            if p.key == "pause" { model.setRecordingPaused(v.bool); return }
            if let a = armIndex(p.key) {
                let count = a.bus ? 6 : 8
                guard (0..<count).contains(a.index) else { throw ControlError("no such arm index") }
                try model.setArm(bus: a.bus, a.index, v.bool)
            }
        case .balance:
            guard let d = v.double else { return }
            switch p.key {
            case "auto": model.setAutoLevel(v.bool)
            case "target": model.updateAutoLevel { $0.targetLUFS = Float(d.rounded()) }
            case "gate": model.updateAutoLevel { $0.gateLUFS = Float(d.rounded()) }
            case "range": model.updateAutoLevel { $0.rangeDB = Float(d.rounded()) }
            case "speed": model.updateAutoLevel { $0.speed = Int(d.rounded()) }
            default: if v.bool { model.runBalance() }
            }
        case .scene:
            guard case .string(let name) = v else { return }
            if p.key == "load" { try model.loadScene(name) } else { model.saveScene(name) }
        }
    }

    /// Toggles a boolean path (shortcuts, MIDI notes).
    func toggle(_ p: ControlPath) throws {
        guard case .bool = try kind(p) else { throw ControlError("\(p.canonical) is not on/off") }
        try set(p, .number(try get(p).bool ? 0 : 1))
    }

    // MARK: Text protocol (spec §4)

    /// Runs a script of `Path = value;` / `Path;` statements. Returns reply lines.
    func run(script: String) -> [String] {
        var replies: [String] = []
        for stmt in splitStatements(script) {
            do {
                if let eq = stmt.firstIndex(of: "=") {
                    let path = try ControlPath.parse(String(stmt[..<eq]))
                    guard let v = ControlValue.parse(String(stmt[stmt.index(after: eq)...])) else { throw ControlError("bad value in '\(stmt)'") }
                    try set(path, v)
                } else {
                    let path = try ControlPath.parse(stmt)
                    let v = try get(path)
                    let isBool: Bool = { if case .bool = (try? kind(path)) { return true }; return false }()
                    replies.append("\(path.canonical) = \(v.text(boolean: isBool));")
                }
            } catch {
                replies.append("error: \(error)")
            }
        }
        return replies
    }

    /// Splits on `;` and newlines, ignoring separators inside quotes.
    private func splitStatements(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quoted = false
        for ch in s {
            if ch == "\"" { quoted.toggle() }
            if !quoted && (ch == ";" || ch == "\n" || ch == "\r") {
                let t = cur.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { out.append(t) }
                cur = ""
            } else { cur.append(ch) }
        }
        let t = cur.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { out.append(t) }
        return out
    }
}
