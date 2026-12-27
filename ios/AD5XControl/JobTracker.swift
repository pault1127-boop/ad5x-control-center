// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Port of JobTracker.java: tracks explicitly observed jobs; never guesses a success from a lost connection.
final class JobTracker {
    struct Alert { let title, message, titleEn, messageEn, titleZh, messageZh: String }
    private var active: JSON?
    private var entries: [JSON] = []
    private(set) var observedSeconds: Double = 0
    private var lastError = "", failures = 0, lostNotice = false, dirty = false
    private var lastSaved: Int64 = 0

    init(_ saved: String) {
        guard let root = jsonObject(saved) as? JSON else { return }
        active = root["active"] as? JSON
        entries = (root["entries"] as? [Any])?.compactMap { $0 as? JSON } ?? []
        let o = root.num("observedSeconds") ?? -1
        if o.isFinite && o >= 0 { observedSeconds = o } else { observedSeconds = entries.reduce(0) { $0 + Self.duration($1) } }
        lastError = root.str("lastError")
    }
    private static func duration(_ item: JSON) -> Double { let d = item.num("elapsed") ?? 0; return d.isFinite && d >= 0 && d <= 1e8 ? d : 0 }
    private static func code(_ d: JSON) -> String {
        let c = d.str("errorCode").trimmingCharacters(in: .whitespaces)
        return ["0", "0000", "E0000"].contains(c) ? "" : c
    }
    func observe(_ r: PrinterClient.Result, _ now: Int64) -> [Alert] {
        var alerts: [Alert] = []
        guard let d = r.data else {
            failures += 1
            if failures >= 3, active != nil, !lostNotice {
                lostNotice = true
                alerts.append(Alert(title: "AD5X · Sin conexión", message: "No se reciben datos de la impresión. Comprueba la impresora.", titleEn: "AD5X · Offline",
                                    messageEn: "No print data is being received. Check the printer.", titleZh: "AD5X · 连接中断", messageZh: "无法接收打印数据，请检查打印机。"))
            }
            return alerts
        }
        failures = 0; lostNotice = false
        let state = ControlPolicy.state(d), name = ControlPolicy.file(d), error = Self.code(d)
        let err = state == "error" || !error.isEmpty
        let marker = err ? (error.isEmpty ? "estado_error" : error) : ""
        if marker != lastError {
            if !marker.isEmpty {
                alerts.append(Alert(title: "AD5X · Aviso de impresora", message: error.isEmpty ? "La impresora ha comunicado un error." : "Código \(error). Consulta el panel físico.",
                                    titleEn: "AD5X · Printer alert", messageEn: error.isEmpty ? "The printer reported an error." : "Code \(error). Check the physical screen.",
                                    titleZh: "AD5X · 打印机警告", messageZh: error.isEmpty ? "打印机报告了错误。" : "错误代码 \(error)。请查看打印机屏幕。"))
            }
            lastError = marker; dirty = true
        }
        let elapsed = ControlPolicy.elapsed(d)
        if ControlPolicy.active(state) && !name.isEmpty {
            if let a = active, name != a.str("name") || (elapsed.isFinite && elapsed + 5 < (a.num("elapsed") ?? 0)) { finish("unknown", now, &alerts) }
            if active == nil { active = ["name": name, "observedAt": now]; dirty = true }
            updateActive(d, now)
        } else if let a = active {
            if state == "completed" || state == "cancel" {
                if name.isEmpty || name == a.str("name") { updateActive(d, now); finish(state == "completed" ? "completed" : "canceled", now, &alerts) }
                else { finish("unknown", now, &alerts) }
            } else if state == "ready" { finish("unknown", now, &alerts) }
        }
        return alerts
    }
    private func updateActive(_ d: JSON, _ now: Int64) {
        guard var a = active else { return }
        let dur = ControlPolicy.elapsed(d)
        if dur.isFinite && dur >= 0 { a["elapsed"] = max(dur, a.num("elapsed") ?? 0) }
        if let p = d.num("printProgress"), p.isFinite, p >= 0, p <= 1 { a["progress"] = max(p, a.num("progress") ?? 0) }
        if let g = d.num("estimatedRightWeight"), g.isFinite, g > 0, g <= 100000 { a["estimatedGrams"] = max(g, a.num("estimatedGrams") ?? 0) }
        a["lastSeenAt"] = now
        active = a
    }
    private func finish(_ outcome: String, _ now: Int64, _ alerts: inout [Alert]) {
        guard var a = active else { return }
        observedSeconds += Self.duration(a)
        a["outcome"] = outcome; a["endedAt"] = now
        if outcome == "completed" { a["progress"] = 1 }
        entries = [a] + entries.prefix(199)
        let n = a.str("name")
        if outcome == "completed" {
            alerts.append(Alert(title: "AD5X · Impresión finalizada", message: (n.isEmpty ? "Tu trabajo" : n) + " ha terminado.", titleEn: "AD5X · Print complete",
                                messageEn: (n.isEmpty ? "Your job" : n) + " has completed.", titleZh: "AD5X · 打印完成", messageZh: (n.isEmpty ? "打印任务" : n) + " 已完成。"))
        } else if outcome == "canceled" {
            alerts.append(Alert(title: "AD5X · Impresión cancelada", message: (n.isEmpty ? "Tu trabajo" : n) + " fue cancelado.", titleEn: "AD5X · Print cancelled",
                                messageEn: (n.isEmpty ? "Your job" : n) + " was cancelled.", titleZh: "AD5X · 打印已取消", messageZh: (n.isEmpty ? "打印任务" : n) + " 已取消。"))
        }
        active = nil; dirty = true
    }
    func needsSave(_ now: Int64) -> Bool { dirty || (active != nil && now - lastSaved >= 30000) }
    func save(_ now: Int64) -> String {
        dirty = false; lastSaved = now
        return jsonString(["active": active ?? NSNull(), "entries": entries, "lastError": lastError, "observedSeconds": observedSeconds] as JSON)
    }
    func history() -> String { jsonString(entries) }
}

/// Port of WorkshopStore.java: cost/spool/maintenance data per printer, kept on this device.
enum WorkshopStore {
    static func get(_ key: String) -> String { UserDefaults.standard.string(forKey: "workshop_" + key) ?? "{}" }
    static func save(_ key: String, _ serial: String, _ raw: String) -> String {
        if serial.isEmpty { return "Configura primero la impresora." }
        if raw.count > 60000 { return "Datos demasiado grandes." }
        guard let o = jsonObject(raw) as? JSON else { return "Datos no válidos." }
        UserDefaults.standard.set(jsonString(o), forKey: "workshop_" + key)
        return ""
    }
    static func remind(_ key: String, _ seconds: Double) -> Bool {
        let d = UserDefaults.standard
        guard let root = jsonObject(get(key)) as? JSON else { return false }
        let m = root["maintenance"] as? JSON ?? [:]
        let base = m.num("base") ?? 0, prior = m.num("prior") ?? 0, limit = m.num("limit") ?? 1000
        guard base.isFinite, prior.isFinite, limit.isFinite, base >= 0, prior >= 0, limit >= 1 else { return false }
        let sig = "\(base):\(prior):\(limit):\(m.str("done"))"
        if prior + max(0, seconds - base) / 3600 < limit || sig == d.string(forKey: "workshop_" + key + "_reminder") { return false }
        d.set(sig, forKey: "workshop_" + key + "_reminder")
        return true
    }
}
