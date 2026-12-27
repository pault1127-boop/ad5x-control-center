// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Security

/// Settings in UserDefaults (same names as the Android SharedPreferences); the LAN PIN in the Keychain.
enum Store {
    static let d = UserDefaults.standard
    static var ip: String { get { d.string(forKey: "ip") ?? "" } set { d.set(newValue, forKey: "ip") } }
    static var serial: String { get { d.string(forKey: "serial") ?? "" } set { d.set(newValue, forKey: "serial") } }
    static var pin: String {
        get { keychain("pin") ?? "" }
        set { setKeychain("pin", newValue.isEmpty ? nil : newValue) }
    }
    static func bool(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) == nil ? def : d.bool(forKey: k) }
    static func string(_ k: String, _ def: String) -> String { d.string(forKey: k) ?? def }
    static var configured: Bool { PrinterClient.localIP(ip) && PrinterClient.credentials(serial, pin) }

    private static let service = "es.ad5x.control.community.ios"
    private static func keychain(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    private static func setKeychain(_ account: String, _ value: String?) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard let v = value else { return }
        var add = base
        add[kSecValueData as String] = Data(v.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// Small JSON helpers matching org.json's behaviour closely enough for the ported logic.
typealias JSON = [String: Any]
extension Dictionary where Key == String, Value == Any {
    func num(_ k: String) -> Double? {
        guard let v = self[k], !(v is NSNull) else { return nil }
        if let n = v as? NSNumber { if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }; return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }
    func str(_ k: String) -> String {
        guard let v = self[k], !(v is NSNull) else { return "" }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
}
func jsonString(_ o: Any) -> String {
    guard JSONSerialization.isValidJSONObject(o), let d = try? JSONSerialization.data(withJSONObject: o) else { return "{}" }
    return String(decoding: d, as: UTF8.self)
}
func jsonObject(_ s: String) -> Any? { s.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) } }
