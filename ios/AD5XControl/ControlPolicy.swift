// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Port of ControlPolicy.java: a fixed allowlist. No arbitrary G-code, free-form targets or unattended start.
enum ControlPolicy {
    struct Action: Equatable {
        let name: String, jobAction: String, nozzle: Int, bed: Int
        static let PAUSE = Action(name: "PAUSE", jobAction: "pause", nozzle: 0, bed: 0)
        static let RESUME = Action(name: "RESUME", jobAction: "continue", nozzle: 0, bed: 0)
        static let CANCEL = Action(name: "CANCEL", jobAction: "cancel", nozzle: 0, bed: 0)
        static let PLA = Action(name: "PLA", jobAction: "", nozzle: 210, bed: 50)
        static let PETG = Action(name: "PETG", jobAction: "", nozzle: 235, bed: 60)
        static let TPU = Action(name: "TPU", jobAction: "", nozzle: 230, bed: 40)
        static let COOL = Action(name: "COOL", jobAction: "", nozzle: 0, bed: 0)
        var isJob: Bool { !jobAction.isEmpty }
        var isHeating: Bool { ["PLA", "PETG", "TPU"].contains(name) }
        var isAdjustment: Bool { name == "SPEED" || name == "FAN" }
    }
    static func parse(_ s: String?) -> Action? {
        guard let s else { return nil }
        for a in [Action.PAUSE, .RESUME, .CANCEL, .PLA, .PETG, .TPU, .COOL] where a.name == s { return a }
        let p = s.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        func digits(_ x: String, _ max: Int) -> Int? { x.count >= 1 && x.count <= max && x.allSatisfy(\.isASCII) && x.allSatisfy(\.isNumber) ? Int(x) : nil }
        if p.count == 2, let n = digits(p[1], 3) {
            if (p[0] == "SPEED" && (50...150).contains(n)) || (p[0] == "FAN" && (0...100).contains(n)) { return Action(name: p[0], jobAction: "", nozzle: n, bed: 0) }
        }
        if p.count == 3, let n = digits(p[1], 3), let b = digits(p[2], 2) {
            if (p[0] == "PLA" && (180...230).contains(n) && b <= 65) || (p[0] == "PETG" && (210...260).contains(n) && b <= 85) || (p[0] == "TPU" && (200...245).contains(n) && b <= 65) {
                return Action(name: p[0], jobAction: "", nozzle: n, bed: b)
            }
        }
        return nil
    }
    static func state(_ d: JSON?) -> String { (d?.str("status") ?? "").lowercased() }
    static func file(_ d: JSON?) -> String { (d?.str("printFileName") ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    static func paused(_ s: String) -> Bool { s == "pause" || s == "paused" }
    static func active(_ s: String) -> Bool { s == "printing" || paused(s) || s == "pausing" || s == "canceling" }
    static func elapsed(_ d: JSON?) -> Double { d?.num("printDuration") ?? .nan }
    /// More than one toolhead (Creator 5 / 5 Pro). The preheat command names only "rightNozzle", so on these printers
    /// it isn't clear which head would heat: presets stay off until that's verified.
    static func multiToolhead(_ d: JSON?) -> Bool {
        guard let d else { return false }
        if let n = d.num("nozzleCnt"), n > 1 { return true }
        return ((d["nozzleTemps"] as? [Any])?.count ?? 0) > 1
    }
    static func sameJob(_ d: JSON?, _ expected: String?, _ prior: Double) -> Bool {
        guard let e = expected, !e.isEmpty, e == file(d) else { return false }
        let now = elapsed(d)
        return !(prior.isFinite && now.isFinite && now + 5 < prior)
    }
    static func allowed(_ a: Action?, _ d: JSON?, _ expected: String?, _ prior: Double) -> String {
        guard let a, let d else { return "No hay datos recientes para ejecutar la orden." }
        let s = state(d)
        let e = d.str("errorCode").trimmingCharacters(in: .whitespaces)
        if (a.isHeating || a.isAdjustment || a == .RESUME) && !e.isEmpty && !["0", "0000", "E0000"].contains(e) {
            return "Hay un aviso de la impresora. Comprueba su pantalla antes de calentar o reanudar."
        }
        if a.isAdjustment { return s == "printing" && sameJob(d, expected, prior) ? "" : "El trabajo ha cambiado o no está imprimiendo." }
        if a.isJob {
            if !sameJob(d, expected, prior) { return "El trabajo ha cambiado o no se ha identificado. No se envió ninguna orden." }
            if a == .PAUSE && s == "printing" { return "" }
            if a == .RESUME && paused(s) { return "" }
            if a == .CANCEL && (s == "printing" || paused(s)) { return "" }
            return "La impresora ya no está en un estado compatible con esa acción."
        }
        if a.isHeating {
            if multiToolhead(d) { return "El precalentamiento rápido aún no está verificado en impresoras con varios cabezales. Usa la pantalla de la impresora." }
            return s == "ready" ? "" : "El precalentamiento solo se habilita cuando la impresora está preparada y sin impresión."
        }
        if a == .COOL {
            if s == "ready" { return "" }
            if s == "heating" && file(d).isEmpty && d.num("printProgress") == 0 && d.num("printDuration") == 0 { return "" }
            return "Para no afectar una impresión, apaga los calentadores desde la pantalla física si el estado no es seguro."
        }
        return "Acción no permitida."
    }
    static func payload(_ a: Action) -> JSON {
        if a.isJob { return ["cmd": "jobCtl_cmd", "args": ["jobID": "", "action": a.jobAction]] }
        if a.isAdjustment { return ["cmd": "printerCtl_cmd", "args": [a.name == "SPEED" ? "speed" : "coolingFan": a.nozzle]] }
        return ["cmd": "temperatureCtl_cmd", "args": ["rightNozzle": a.nozzle, "platform": a.bed]]
    }
    static func verified(_ a: Action?, _ d: JSON?, _ expected: String?, _ prior: Double) -> Bool {
        guard let a, let d else { return false }
        let s = state(d)
        if a == .CANCEL { return s == "cancel" && (file(d).isEmpty || file(d) == expected) }
        if a == .PAUSE { return paused(s) && sameJob(d, expected, prior) }
        if a == .RESUME { return s == "printing" && sameJob(d, expected, prior) }
        if a.isAdjustment {
            let v = d.num(a.name == "SPEED" ? "printSpeedAdjust" : "coolingFanSpeed") ?? .nan
            return s == "printing" && sameJob(d, expected, prior) && abs(v - Double(a.nozzle)) <= 1
        }
        let n = d.num("rightTargetTemp") ?? .nan, b = d.num("platTargetTemp") ?? .nan
        if a == .COOL { return n.isFinite && b.isFinite && n <= 0 && b <= 0 && n >= -100 && b >= -100 }
        return abs(n - Double(a.nozzle)) <= 1 && abs(b - Double(a.bed)) <= 1
    }
    static func label(_ a: Action) -> String {
        if a == .PAUSE { return "Pausar" }
        if a == .RESUME { return "Reanudar" }
        if a == .CANCEL { return "Cancelar impresión" }
        if a == .COOL { return "Apagar calentadores" }
        if a.isAdjustment { return (a.name == "SPEED" ? "Velocidad" : "Ventilador de capa") + " \(a.nozzle) %" }
        return "Precalentar " + a.name
    }
}
