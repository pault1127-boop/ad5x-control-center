// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit
import UserNotifications

func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
func monoMs() -> Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }

/// Port of MonitorState.java + MonitorService.java. Polls the configured printer every ~3 s (5 s after a failure)
/// while the app is open. iPadOS doesn't allow continuous background polling, so monitoring pauses when the app
/// is in the background and picks up again when it returns; the dashboard shows that honestly.
@MainActor
final class Monitor {
    static let shared = Monitor()
    struct Pending { let token: Int64; let action: ControlPolicy.Action; let file: String; let duration: Double; let requestedAt: Int64; var sentAt: Int64 = 0 }

    private let window: Int64 = 15 * 60 * 1000
    private var history: [JSON] = []
    private var epoch: Int64 = 0, lastGoodAt: Int64 = 0, sampledAt: Int64 = 0
    private(set) var running = false
    private var latest: JSON?
    private var error = ""
    private var command: Pending?
    private var controlMessage = "", controlLevel = ""
    private var loop: Task<Void, Never>?
    private var activeIP = "", activeSN = "", activePIN = ""
    private var tracker: JobTracker?
    private(set) var trackerKey = ""

    static func key(_ sn: String) -> String { "jobs_" + SHA256.hash(data: Data(sn.utf8)).map { String(format: "%02x", $0) }.joined() }

    // MARK: lifecycle
    func start(restart: Bool = false) {
        guard Store.configured, Store.bool("monitorEnabled", true) else { return }
        let ip = Store.ip, sn = Store.serial, pin = Store.pin
        if !restart, running, ip == activeIP, sn == activeSN, pin == activePIN { return }
        loop?.cancel()
        abandon()
        activeIP = ip; activeSN = sn; activePIN = pin
        trackerKey = Self.key(sn)
        tracker = JobTracker(UserDefaults.standard.string(forKey: trackerKey) ?? "{}")
        epoch += 1; running = true; latest = nil; sampledAt = 0; error = ""
        let token = epoch
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isCurrent(token) else { return }
                let r = await PrinterClient.fetch(ip, sn, pin)
                self.record(token, r)
                try? await Task.sleep(for: .milliseconds(r.data != nil ? 3000 : 5000))
            }
        }
    }
    func stop() {
        abandon()
        if running, !history.isEmpty { history.append(["t": nowMs(), "n": NSNull(), "b": NSNull()]) }
        loop?.cancel(); loop = nil
        epoch += 1; running = false; latest = nil; sampledAt = 0; error = ""
    }
    func clear() {
        stop(); controlMessage = ""; controlLevel = ""; lastGoodAt = 0; history.removeAll()
    }
    func isCurrent(_ t: Int64) -> Bool { running && epoch == t }

    // MARK: readings
    private func temperature(_ d: JSON?, _ k: String) -> Any {
        guard let n = d?.num(k), n.isFinite, n >= 0, n <= 500 else { return NSNull() }
        return n
    }
    /// The nozzle feeding the job: on multi-toolhead printers rightTemp mirrors toolhead 1, not the active one.
    private func nozzle(_ d: JSON?) -> Any {
        if let d, (d.num("nozzleCnt") ?? 0) > 1, let temps = d["nozzleTemps"] as? [Any],
           let slot = (d["matlStationInfo"] as? JSON)?.num("currentSlot"), slot >= 1, Int(slot) <= temps.count {
            if let n = (temps[Int(slot) - 1] as? NSNumber)?.doubleValue, n.isFinite, n >= 0, n <= 500 { return n }
            return NSNull()
        }
        return temperature(d, "rightTemp")
    }
    private func record(_ token: Int64, _ r: PrinterClient.Result) {
        guard isCurrent(token) else { return }
        let now = nowMs()
        if let last = history.last?.num("t"), Int64(last) > now { history.removeAll() }
        sampledAt = now; latest = r.data; error = r.error
        if latest != nil { lastGoodAt = now }
        observeCommand(latest)
        history.append(["t": now, "n": nozzle(latest), "b": temperature(latest, "platTemp")])
        prune(now)
        guard let t = tracker, !trackerKey.isEmpty else { return }
        let alerts = t.observe(r, now)
        if t.needsSave(now) { UserDefaults.standard.set(t.save(now), forKey: trackerKey) }
        if Store.bool("alertsEnabled", true) {
            for a in alerts { notify(a) }
            if WorkshopStore.remind(trackerKey, t.observedSeconds) {
                notify(.init(title: "AD5X · Mantenimiento", message: "Se ha alcanzado el intervalo configurado. Consulta Taller → Mantenimiento.", titleEn: "AD5X · Maintenance",
                             messageEn: "The configured interval has been reached. See Workshop → Maintenance.", titleZh: "AD5X · 维护", messageZh: "已达到设定的维护间隔。请查看工具箱 → 维护。"))
            }
        }
    }
    private func prune(_ now: Int64) {
        while let f = history.first, history.count > 400 || Int64(f.num("t") ?? 0) < now - window { history.removeFirst() }
    }
    func snapshot() -> String {
        prune(nowMs())
        let o: JSON = ["enabled": Store.bool("monitorEnabled", true), "running": running, "latest": latest ?? NSNull(), "error": error,
                       "sampledAt": sampledAt, "lastGoodAt": lastGoodAt, "history": history, "controlBusy": command != nil,
                       "controlMessage": controlMessage, "controlLevel": controlLevel]
        return jsonString(o)
    }
    func jobHistory() -> String {
        let sn = Store.serial
        if sn.isEmpty { return "[]" }
        let k = Self.key(sn)
        if k == trackerKey, let t = tracker { return t.history() }
        return JobTracker(UserDefaults.standard.string(forKey: k) ?? "{}").history()
    }
    func observedSeconds() -> Double {
        let sn = Store.serial
        if sn.isEmpty { return 0 }
        let k = Self.key(sn)
        if k == trackerKey, let t = tracker { return t.observedSeconds }
        return JobTracker(UserDefaults.standard.string(forKey: k) ?? "{}").observedSeconds
    }

    // MARK: guarded commands (same checks as MonitorState / MonitorService)
    private func abandon() {
        if command != nil { controlMessage = "Monitor interrumpido: resultado de la orden no confirmado. Consulta la impresora."; controlLevel = "error"; command = nil }
    }
    private func observeCommand(_ d: JSON?) {
        guard let c = command, c.sentAt != 0 else { return }
        if ControlPolicy.verified(c.action, d, c.file, c.duration) {
            controlMessage = ControlPolicy.label(c.action) + " · confirmado por lectura de estado."; controlLevel = "success"; command = nil
        } else if monoMs() - c.sentAt >= 25000 {
            controlMessage = "Resultado no confirmado. Comprueba la pantalla física; no se ha repetido la orden."; controlLevel = "error"; command = nil
        }
    }
    private func finish(_ token: Int64, _ msg: String, _ level: String) {
        guard let c = command, c.token == token, isCurrent(token) else { return }
        command = nil; controlMessage = msg; controlLevel = level
    }
    /// visible: the dashboard is on screen (the app is in the foreground)
    func submit(_ name: String, _ file: String, _ duration: Double, _ shownAt: Int64, visible: @escaping () -> Bool) -> String {
        guard running, visible(), Store.bool("monitorEnabled", true) else { return "Abre el panel y activa el monitor antes de controlar la impresora." }
        guard let a = ControlPolicy.parse(name) else { return "Acción no permitida." }
        let now = nowMs(), token = epoch
        if latest == nil || now - sampledAt > 15000 || sampledAt > now { return "No hay una lectura reciente de la impresora." }
        if shownAt <= 0 || shownAt > now || now - shownAt > 30000 { return "La lectura anterior ya es antigua. Comprueba el estado y vuelve a confirmar." }
        if command != nil { return "Hay otra orden pendiente. Espera la confirmación." }
        let reason = ControlPolicy.allowed(a, latest, file, duration)
        if !reason.isEmpty { return reason }
        command = Pending(token: token, action: a, file: file, duration: duration, requestedAt: monoMs())
        controlMessage = ControlPolicy.label(a) + " · comprobando estado actual…"; controlLevel = "pending"
        let ip = activeIP, sn = activeSN, pin = activePIN
        Task { [weak self] in
            guard let self else { return }
            @MainActor func expired() -> Bool {
                let asked = self.command?.requestedAt ?? 0
                return !visible() || monoMs() - asked > 15000
            }
            if expired() { self.finish(token, "Orden caducada o panel oculto. No se envió.", "error"); return }
            let before = await PrinterClient.fetch(ip, sn, pin)
            self.record(token, before)
            guard self.command?.token == token else { return }
            let blocked = ControlPolicy.allowed(a, before.data, file, duration)
            if !blocked.isEmpty { self.finish(token, blocked + " No se envió la orden.", "error"); return }
            if expired() || self.command?.token != token { self.finish(token, "El panel dejó de estar visible o la orden caducó. No se envió.", "error"); return }
            // only here is a physical command dispatched, exactly once
            let answer = await PrinterClient.control(ip, sn, pin, a)
            if var c = self.command, c.token == token {
                c.sentAt = monoMs(); self.command = c
                self.controlMessage = answer.data != nil ? "Orden recibida por la impresora; comprobando el resultado…" : "No se pudo confirmar el envío; comprobando el resultado…"
                self.controlLevel = "pending"
                self.record(token, await PrinterClient.fetch(ip, sn, pin))
            }
        }
        return ""
    }

    // MARK: alerts
    /// The printer's own model name ("Creator 5 Pro"), so alerts are titled after the printer in use.
    private var latestModel: String? {
        guard var m = latest?["model"] as? String else { return nil }
        if m.lowercased().hasPrefix("flashforge") { m = String(m.dropFirst(10)) }
        m = String(m.filter { $0.isLetter || $0.isNumber || " .+-".contains($0) }.prefix(28)).trimmingCharacters(in: .whitespaces)
        return m.isEmpty ? nil : m
    }
    private func notify(_ a: JobTracker.Alert) {
        let lang = Store.string("uiLanguage", Languages.detect())
        func tr(_ es: String, _ en: String, _ zh: String) -> String { lang == "zh" ? zh : lang == "es" ? es : Languages.notification(lang, en) }
        let c = UNMutableNotificationContent()
        var title = tr(a.title, a.titleEn, a.titleZh)
        if let model = latestModel, title.hasPrefix("AD5X · ") { title = model + " · " + title.dropFirst(7) }
        c.title = title; c.body = tr(a.message, a.messageEn, a.messageZh); c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}
