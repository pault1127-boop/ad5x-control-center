// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Port of PrinterClient.java: one fixed private IPv4 address, two allowlisted routes, no redirects, no proxy,
/// bounded timeouts and response size. Only a fixed set of telemetry fields reaches the dashboard.
enum PrinterClient {
    struct Result { let data: JSON?; let error: String }

    static func localIP(_ ip: String) -> Bool {
        guard ip.range(of: #"^[0-9]{1,3}(\.[0-9]{1,3}){3}$"#, options: .regularExpression) != nil else { return false }
        let parts = ip.split(separator: ".").map(String.init)
        var n: [Int] = []
        for p in parts {
            guard let v = Int(p), v <= 255, !(p.count > 1 && p.hasPrefix("0")) else { return false }
            n.append(v)
        }
        return n[0] == 10 || (n[0] == 172 && n[1] >= 16 && n[1] <= 31) || (n[0] == 192 && n[1] == 168)
    }
    static func credentials(_ sn: String, _ pin: String) -> Bool { !sn.isEmpty && sn.count <= 100 && !pin.isEmpty && pin.count <= 50 }

    /// Fields passed to the dashboard. The last four are reported by multi-toolhead printers (Creator 5 / 5 Pro).
    static let fields = ["status", "printFileName", "printProgress", "estimatedTime", "printDuration", "printLayer", "targetPrintLayer", "rightTemp",
                         "rightTargetTemp", "platTemp", "platTargetTemp", "coolingFanSpeed", "printSpeedAdjust", "errorCode", "firmwareVersion",
                         "matlStationInfo", "jobID", "estimatedRightWeight", "nozzleTemps", "nozzleTargetTemps", "nozzleCnt", "model"]

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? { nil }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        c.timeoutIntervalForRequest = 3.5
        c.timeoutIntervalForResource = 5
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpShouldSetCookies = false
        return URLSession(configuration: c, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func fetch(_ ip: String, _ sn: String, _ pin: String) async -> Result { await request(ip, sn, pin, nil) }
    static func control(_ ip: String, _ sn: String, _ pin: String, _ a: ControlPolicy.Action) async -> Result {
        await request(ip, sn, pin, ControlPolicy.payload(a))
    }

    private static func request(_ ip: String, _ sn: String, _ pin: String, _ payload: JSON?) async -> Result {
        guard localIP(ip), credentials(sn, pin), let url = URL(string: "http://\(ip):8898" + (payload == nil ? "/detail" : "/control")) else {
            return Result(data: nil, error: "Datos de conexión no válidos.")
        }
        var body: JSON = ["serialNumber": sn, "checkCode": pin]
        if let p = payload { body["payload"] = p }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        r.httpBody = jsonString(body).data(using: .utf8)
        do {
            let (data, resp) = try await session.data(for: r)
            let http = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if http != 200 { return Result(data: nil, error: "Respuesta HTTP \(http). Comprueba la red local y el firmware.") }
            if data.count > 512 * 1024 { return Result(data: nil, error: "No se pudo consultar la impresora. Revisa la IP, la red y el modo Solo LAN.") }
            guard let root = jsonObject(String(decoding: data, as: UTF8.self)) as? JSON else {
                return Result(data: nil, error: "Respuesta inesperada. Puede ser una variante de firmware.")
            }
            let code = root.num("code").map(Int.init) ?? Int.min
            if code != 0 {
                let m: String
                switch code {
                case 1: m = "La impresora ha rechazado el número de serie o PIN."
                case -2: m = "Activa el modo Solo LAN en la impresora."
                case -1: m = "La impresora no acepta esta consulta. Revisa los datos o el firmware."
                default: m = "La impresora respondió con un código no reconocido."
                }
                return Result(data: nil, error: m)
            }
            if payload != nil { return Result(data: ["ack": true], error: "") }
            guard let detail = root["detail"] as? JSON, !detail.str("status").isEmpty else {
                return Result(data: nil, error: "Respuesta inesperada. Puede ser una variante de firmware.")
            }
            // avoid forwarding unrelated registration codes and identifiers into the UI
            var safe: JSON = [:]
            for f in fields { if let v = detail[f] { safe[f] = v } }
            return Result(data: safe, error: "")
        } catch let e as URLError where e.code == .timedOut {
            return Result(data: nil, error: "Tiempo de espera agotado. Comprueba que la impresora está encendida y en tu wifi.")
        } catch {
            return Result(data: nil, error: "No se pudo consultar la impresora. Revisa la IP, la red y el modo Solo LAN.")
        }
    }
}

/// Port of CameraClient.java: one bounded JPEG snapshot from the configured printer's camera.
enum CameraClient {
    static func snapshot(_ ip: String) async throws -> String {
        guard PrinterClient.localIP(ip), let url = URL(string: "http://\(ip):8080/?action=snapshot") else { throw URLError(.badURL) }
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]; c.timeoutIntervalForRequest = 2.5; c.timeoutIntervalForResource = 3.5
        let (d, resp) = try await URLSession(configuration: c).data(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, d.count >= 4, d.count <= 500_000,
              d[d.startIndex] == 0xFF, d[d.startIndex + 1] == 0xD8, d[d.endIndex - 2] == 0xFF, d[d.endIndex - 1] == 0xD9 else { throw URLError(.cannotDecodeContentData) }
        return "data:image/jpeg;base64," + d.base64EncodedString()
    }
}
