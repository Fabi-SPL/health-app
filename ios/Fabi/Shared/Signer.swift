import CryptoKit
import Foundation
import Security

// Signs every call with a key of this phone. On an iPhone the key is made inside the security chip and cannot leave it,
// so a copied login is worth nothing. App, widget and ping extension share it the way they share the login.
// What gets signed is written down once more in partner/sign.mjs, where the door checks it.
enum Signer {
    private static let tag = Data("fabi.door.phone".utf8)
    private static let shape: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits as String: 256]

    // how far this phone's clock is off, told by the door
    static var clockOff: Double {
        get { UserDefaults.standard.double(forKey: "clockoff") }
        set { UserDefaults.standard.set(newValue, forKey: "clockoff") }
    }

    private static func find() -> (key: SecKey?, status: OSStatus) {
        var out: CFTypeRef?
        let q: [String: Any] = [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        let s = SecItemCopyMatching(q as CFDictionary, &out)
        if s == errSecSuccess, let out, CFGetTypeID(out) == SecKeyGetTypeID() { return ((out as! SecKey), s) }
        #if targetEnvironment(simulator)
        if let d = UserDefaults.standard.data(forKey: "simphone") {
            return (SecKeyCreateWithData(d as CFData, shape.merging([kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]) { a, _ in a } as CFDictionary, nil), errSecSuccess)
        }
        #endif
        return (nil, s)
    }

    // Once per phone, before the first code goes out. The chip first, an ordinary key in this phone's keychain if the chip says no.
    @discardableResult static func make() -> Bool {
        if let k = find().key, signature(k, "probe") != nil { return true }
        for chip in [true, false] {
            SecItemDelete([kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag] as CFDictionary)
            var own: [String: Any] = [kSecAttrIsPermanent as String: true, kSecAttrApplicationTag as String: tag], want = shape
            if chip {
                guard let a = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil) else { continue }
                own[kSecAttrAccessControl as String] = a
                want[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
            } else {
                own[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            want[kSecPrivateKeyAttrs as String] = own
            if SecKeyCreateRandomKey(want as CFDictionary, nil) != nil, let k = find().key, signature(k, "probe") != nil { return true }
        }
        #if targetEnvironment(simulator)
        if let k = SecKeyCreateRandomKey(shape as CFDictionary, nil), let d = SecKeyCopyExternalRepresentation(k, nil) as Data? { UserDefaults.standard.set(d, forKey: "simphone"); return true }
        #endif
        return false
    }

    private static func signature(_ k: SecKey, _ text: String) -> Data? {
        SecKeyCreateSignature(k, .ecdsaSignatureMessageX962SHA256, Data(text.utf8) as CFData, nil) as Data?
    }

    static func text(_ method: String, _ path: String, time: String, once: String, login: String, body: Data) -> String {
        ["fabi1", method, path, time, once, hex(SHA256.hash(data: Data(login.utf8))), hex(SHA256.hash(data: body))].joined(separator: "\n")
    }

    static func headers(_ method: String, _ path: String, login: String, body: Data) throws -> [String: String] {
        let f = find()
        // gone for good means signed out. Not readable, like before the first unlock after a restart, only means not now
        guard let k = f.key else { throw f.status == errSecItemNotFound ? DoorError.signedOut : DoorError.down }
        let time = String(Int64((Date().timeIntervalSince1970 + clockOff) * 1000)), once = hex((0..<16).map { _ in UInt8.random(in: 0...255) })
        guard let open = SecKeyCopyPublicKey(k), let pub = SecKeyCopyExternalRepresentation(open, nil) as Data?,
              let sig = signature(k, text(method, path, time: time, once: once, login: login, body: body)) else { throw DoorError.down }
        return ["x-pub": url(pub), "x-time": time, "x-once": once, "x-sig": url(sig)]
    }

    private static func hex(_ b: some Sequence<UInt8>) -> String { b.map { String(format: "%02x", $0) }.joined() }
    private static func url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
