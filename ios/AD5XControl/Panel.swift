// SPDX-License-Identifier: GPL-3.0-only
import UIKit
import WebKit
import UserNotifications

/// The dashboard host. The web UI calls `NativePanel.method(...)` synchronously, as on Android. WKWebView has no
/// synchronous native bridge, so a tiny script defines `NativePanel` and routes each call through `prompt()`,
/// which WebKit answers through the UI delegate before the script continues.
@MainActor
final class Panel {
    static let shared = Panel()
    let controller = PanelController()
    private(set) var visible = false

    func visibility(_ v: Bool) {
        visible = v
        controller.web.evaluateJavaScript("window.panelVisibility && window.panelVisibility(\(v))")
        UIApplication.shared.isIdleTimerDisabled = v && Store.bool("awake", true)
        if v, Store.bool("monitorEnabled", true), Store.configured { Monitor.shared.start(); askForNotifications() }
        if !v { Monitor.shared.stop() }   // iPadOS suspends background apps; stop cleanly instead of half-running
    }
    private func askForNotifications() {
        guard Store.bool("alertsEnabled", true), !Store.bool("notificationPrompted", false) else { return }
        Store.d.set(true, forKey: "notificationPrompted")
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: the bridge
    static let shim = """
    (function(){
      if (window.NativePanel) return;
      function call(m, a){ return prompt('\\u0000np:' + JSON.stringify({m: m, a: Array.prototype.slice.call(a)})); }
      function s(m){ return function(){ var r = call(m, arguments); return r == null ? '' : r; }; }
      function b(m){ return function(){ return call(m, arguments) === 'true'; }; }
      function n(m){ return function(){ var v = Number(call(m, arguments)); return isFinite(v) ? v : 0; }; }
      function v(m){ return function(){ call(m, arguments); }; }
      window.NativePanel = {
        getUiLanguage: s('getUiLanguage'), setUiLanguage: v('setUiLanguage'),
        getDashboardMode: s('getDashboardMode'), setDashboardMode: v('setDashboardMode'),
        getAppearance: s('getAppearance'), saveAppearance: v('saveAppearance'),
        communityAction: v('communityAction'),
        getConfig: s('getConfig'), saveConfig: s('saveConfig'), forgetConfig: v('forgetConfig'),
        getSnapshot: s('getSnapshot'), getWorkshop: s('getWorkshop'), saveWorkshop: s('saveWorkshop'),
        observedSeconds: n('observedSeconds'), requestCamera: b('requestCamera'), openCamera: v('openCamera'),
        getJobHistory: s('getJobHistory'), sendControl: s('sendControl'), setMonitoring: v('setMonitoring'),
        backgroundMonitoring: function(){ return false; }
      };
      // a dashboard, not a document: no text selection or callouts on long press, except in form fields
      document.addEventListener('DOMContentLoaded', function(){
        var st = document.createElement('style');
        st.textContent = 'body{-webkit-user-select:none;user-select:none;-webkit-touch-callout:none}input,textarea,select{-webkit-user-select:text;user-select:text}';
        document.head.appendChild(st);
      });
    })();
    """

    private var cameraBusy = false
    func handle(_ method: String, _ a: [Any]) -> String {
        func S(_ i: Int) -> String { i < a.count ? (a[i] as? String ?? (a[i] as? NSNumber)?.stringValue ?? "") : "" }
        func B(_ i: Int) -> Bool { i < a.count ? ((a[i] as? Bool) ?? ((a[i] as? NSNumber)?.boolValue ?? false)) : false }
        func D(_ i: Int) -> Double { i < a.count ? ((a[i] as? NSNumber)?.doubleValue ?? Double(S(i)) ?? .nan) : .nan }
        let mon = Monitor.shared
        switch method {
        case "getUiLanguage": return Store.string("uiLanguage", Languages.detect())
        case "setUiLanguage": Store.d.set(Languages.valid(S(0)), forKey: "uiLanguage"); return ""
        case "getDashboardMode": return Store.string("dashboardMode", "normal") == "instrument" ? "instrument" : "normal"
        case "setDashboardMode": Store.d.set(S(0) == "instrument" ? "instrument" : "normal", forKey: "dashboardMode"); return ""
        case "getAppearance":
            return jsonString(["accent": Store.string("accent", "mint"), "swap": Store.bool("swap", false), "graph": Store.bool("graph", true), "slots": Store.bool("slots", true)] as JSON)
        case "saveAppearance":
            let accent = ["cyan", "violet"].contains(S(0)) ? S(0) : "mint"
            Store.d.set(accent, forKey: "accent"); Store.d.set(B(1), forKey: "swap"); Store.d.set(B(2), forKey: "graph"); Store.d.set(B(3), forKey: "slots"); return ""
        case "communityAction": community(S(0)); return ""
        case "getConfig":
            return jsonString(["ip": Store.ip, "serial": Store.serial, "pin": Store.pin, "awake": Store.bool("awake", true), "alerts": Store.bool("alertsEnabled", true)] as JSON)
        case "saveConfig":
            let ip = S(0).trimmingCharacters(in: .whitespaces), sn = S(1).trimmingCharacters(in: .whitespaces), pin = S(2).trimmingCharacters(in: .whitespaces)
            if !PrinterClient.localIP(ip) { return "Introduce una IP privada IPv4 válida (por ejemplo 192.168.1.50)." }
            if !PrinterClient.credentials(sn, pin) { return "Introduce el número de serie y el PIN completos." }
            let changed = ip != Store.ip || sn != Store.serial || pin != Store.pin
            Store.ip = ip; Store.serial = sn; Store.pin = pin
            Store.d.set(B(3), forKey: "awake"); Store.d.set(B(4), forKey: "alertsEnabled"); Store.d.set(true, forKey: "monitorEnabled")
            if changed { mon.clear() }
            UIApplication.shared.isIdleTimerDisabled = visible && B(3)
            if visible { mon.start(restart: changed); askForNotifications() }
            return ""
        case "forgetConfig":
            Store.ip = ""; Store.serial = ""; Store.pin = ""; Store.d.set(false, forKey: "monitorEnabled"); mon.clear(); return ""
        case "getSnapshot": return mon.snapshot()
        case "getWorkshop": return WorkshopStore.get(Monitor.key(Store.serial))
        case "saveWorkshop": return WorkshopStore.save(Monitor.key(Store.serial), Store.serial, S(0))
        case "observedSeconds": return String(mon.observedSeconds())
        case "requestCamera": return requestCamera(Int(D(0).isFinite ? D(0) : 0)) ? "true" : "false"
        case "openCamera":
            if visible, Store.configured, let u = URL(string: "http://\(Store.ip):8080/?action=stream") { UIApplication.shared.open(u) }
            return ""
        case "getJobHistory": return mon.jobHistory()
        case "sendControl":
            guard visible else { return "El panel debe estar visible para enviar una orden." }
            return mon.submit(S(0), S(1), D(2), Int64(D(3).isFinite ? D(3) : 0)) { [weak self] in self?.visible == true && Store.bool("monitorEnabled", true) }
        case "setMonitoring":
            if B(0) && !Store.configured { return "" }
            Store.d.set(B(0), forKey: "monitorEnabled")
            if B(0) { if visible { mon.start(); askForNotifications() } } else { mon.stop() }
            return ""
        default: return ""
        }
    }
    private func requestCamera(_ id: Int) -> Bool {
        guard visible, Store.configured, !cameraBusy else { return false }
        cameraBusy = true
        let ip = Store.ip
        Task {
            var data = "", err = ""
            do { data = try await CameraClient.snapshot(ip) } catch { err = "No hay imagen de la cámara. Comprueba que esté instalada y activa." }
            cameraBusy = false
            guard visible, ip == Store.ip else { return }
            _ = try? await controller.web.evaluateJavaScript("window.cameraResult && window.cameraResult(\(id), \(jsonString([data]).dropFirst().dropLast()), \(jsonString([err]).dropFirst().dropLast()))")
        }
        return true
    }
    private func community(_ action: String) {
        guard visible else { return }
        let project = "https://github.com/kokozero/ad5x-control-center"
        let lang = Store.string("uiLanguage", Languages.detect()), en = lang == "en", zh = lang == "zh"
        if action == "share" {
            let vc = UIActivityViewController(activityItems: [URL(string: project)!], applicationActivities: nil)
            vc.popoverPresentationController?.sourceView = controller.view
            vc.popoverPresentationController?.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.midY, width: 1, height: 1)
            controller.present(vc, animated: true); return
        }
        var url = project
        if action == "contribute" { url += "/blob/main/CONTRIBUTING.md" }
        else if action == "bug" || action == "idea" {
            let bug = action == "bug"
            var body = bug ? (en ? "Steps to reproduce:\n\nExpected:\n\nWhat happened:" : "Pasos para reproducirlo:\n\nResultado esperado:\n\nQué ocurrió:")
                           : (en ? "What would you like to do?\n\nHow would this help?" : "¿Qué te gustaría hacer?\n\n¿En qué te ayudaría?")
            if zh { body = bug ? "重现步骤：\n\n预期结果：\n\n实际结果：" : "希望增加什么功能？\n\n它能解决什么问题？" }
            body = Languages.get(lang, bug ? 14 : 15, body).replacingOccurrences(of: " / ", with: ":\n\n")
            let title = zh ? (bug ? "[问题] " : "[建议] ") : (bug ? "[Bug] " : "[Idea] ")
            var c = URLComponents(string: url + "/issues/new")!
            c.queryItems = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "body", value: body + "\n\n(iPadOS app)")]
            url = c.url?.absoluteString ?? url
        } else if action != "project" { return }
        if let u = URL(string: url) { UIApplication.shared.open(u) }
    }
}

final class PanelController: UIViewController, WKUIDelegate, WKNavigationDelegate {
    private(set) lazy var web: WKWebView = {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.addUserScript(WKUserScript(source: Panel.shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.websiteDataStore = .nonPersistent()
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.isOpaque = false
        w.backgroundColor = UIColor(red: 0x10 / 255, green: 0x18 / 255, blue: 0x20 / 255, alpha: 1)
        w.scrollView.backgroundColor = w.backgroundColor
        w.uiDelegate = self; w.navigationDelegate = self
        return w
    }()
    private var page: URL? { Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "assets") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = web.backgroundColor
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        NSLayoutConstraint.activate([web.leadingAnchor.constraint(equalTo: view.leadingAnchor), web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                                     web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), web.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        // the page may not load anything from the network, as on Android (setBlockNetworkLoads)
        let rules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "no-network", encodedContentRuleList: rules) { [weak self] list, _ in
            guard let self else { return }
            if let list { self.web.configuration.userContentController.add(list) }
            if let p = self.page { self.web.loadFileURL(p, allowingReadAccessTo: p.deletingLastPathComponent()) }
        }
    }
    // only the bundled dashboard itself
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let u = a.request.url, let p = page else { return .cancel }
        return u.isFileURL && u.standardizedFileURL.path == p.standardizedFileURL.path ? .allow : .cancel
    }
    // the synchronous bridge
    func webView(_ w: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        guard frame.isMainFrame, frame.request.url?.isFileURL == true, prompt.hasPrefix("\u{0}np:"),
              let call = jsonObject(String(prompt.dropFirst(4))) as? JSON, let m = call["m"] as? String else { return nil }
        return Panel.shared.handle(m, call["a"] as? [Any] ?? [])
    }
    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default))
        present(a, animated: true)
    }
    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await withCheckedContinuation { cont in
            let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in cont.resume(returning: false) })
            a.addAction(UIAlertAction(title: "OK", style: .default) { _ in cont.resume(returning: true) })
            present(a, animated: true)
        }
    }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { w.evaluateJavaScript("window.panelVisibility && window.panelVisibility(\(Panel.shared.visible))") }
}
