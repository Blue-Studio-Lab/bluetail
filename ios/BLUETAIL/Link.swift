import CryptoKit
import Foundation
import LocalAuthentication
import Network
import Security
import UIKit

typealias J = [String: Any]

// The computer said no, as opposed to a connection that failed.
struct Refused: LocalizedError { let m: String; var errorDescription: String? { NSLocalizedString(m, comment: "") } }

struct Oops: LocalizedError {
    let m: String
    init(_ m: String) { self.m = m }
    var errorDescription: String? { m }
}

extension Data {
    var b64u: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    init?(b64u s: String) {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        self.init(base64Encoded: t)
    }
    mutating func be<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
    mutating func be(_ v: Float) { be(v.bitPattern) }
    func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(self[startIndex + at + $1]) } }
    func u16(_ at: Int) -> Int { Int(self[startIndex + at]) << 8 | Int(self[startIndex + at + 1]) }
    func f32(_ at: Int) -> CGFloat { CGFloat(Float(bitPattern: u32(at))) }
}

func proofText(_ kind: String, _ parts: String...) -> Data { Data(("BLUETAIL/1 " + kind + "\n" + parts.joined(separator: "\n")).utf8) }

func macOf(_ secret: String, _ text: Data) -> String {
    Data(HMAC<SHA256>.authenticationCode(for: text, using: SymmetricKey(data: Data(b64u: secret) ?? Data()))).b64u
}

enum Chain {
    static func load(_ k: String) -> Data? {
        var o: AnyObject?
        let q: J = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "bluetail", kSecAttrAccount as String: k, kSecReturnData as String: true]
        return SecItemCopyMatching(q as CFDictionary, &o) == errSecSuccess ? o as? Data : nil
    }
    static func save(_ k: String, _ d: Data) {
        let q: J = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "bluetail", kSecAttrAccount as String: k]
        SecItemDelete(q as CFDictionary)
        SecItemAdd(q.merging([kSecValueData as String: d, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]) { $1 } as CFDictionary, nil)
    }
}

// The key that opens the computers. It is made inside the Secure Enclave, cannot leave this iPhone,
// and every use needs Face ID. If the faces enrolled on the phone change, it stops working.
enum PhoneKey {
    #if targetEnvironment(simulator)
    private static func key() throws -> P256.Signing.PrivateKey {
        if let d = Chain.load("key") { return try .init(rawRepresentation: d) }
        let k = P256.Signing.PrivateKey(); Chain.save("key", k.rawRepresentation); return k
    }
    static func sign(_ t: Data, _ c: LAContext) throws -> String { try key().signature(for: t).derRepresentation.b64u }
    static func pub() throws -> String { try key().publicKey.x963Representation.b64u }
    #else
    private static func key(_ c: LAContext? = nil) throws -> SecureEnclave.P256.Signing.PrivateKey {
        if let d = Chain.load("key") { return try .init(dataRepresentation: d, authenticationContext: c) }
        guard let a = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], nil) else { throw Oops("This iPhone could not make a key") }
        let k = try SecureEnclave.P256.Signing.PrivateKey(accessControl: a, authenticationContext: c)
        Chain.save("key", k.dataRepresentation)
        return k
    }
    static func sign(_ t: Data, _ c: LAContext) throws -> String { try key(c).signature(for: t).derRepresentation.b64u }
    static func pub() throws -> String { try key().publicKey.x963Representation.b64u }
    #endif

    static func faceID(_ why: String) async throws -> LAContext {
        let c = LAContext()
        c.localizedFallbackTitle = ""
        #if !targetEnvironment(simulator)
        do { try await c.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: why) } catch let e as LAError {
            if e.code == .biometryNotEnrolled || e.code == .biometryNotAvailable { throw Oops(String(localized: "Turn on Face ID for BLUETAIL in Settings.")) }
            throw e
        }
        #endif
        return c
    }

    static var deviceID: String { get throws { Data(SHA256.hash(data: Data(try pub().utf8)).prefix(12)).b64u } }
}

// One framed, pinned TLS 1.3 connection inside the Tailscale tunnel.
final class Link {
    let c: NWConnection
    let q = DispatchQueue(label: "link", qos: .userInteractive)
    private(set) var hello: J = [:]
    private(set) var ekm = ""
    var onClose: (() -> Void)?
    private var closed = false

    private var door: Door?

    static func to(_ s: Saved) async throws -> Link {
        guard let w = s.door else { return try Link(addr: s.addr, pin: s.id) }
        let (d, port) = try await Door.open(w)
        let l = try Link(addr: "127.0.0.1:\(port)", pin: s.id)
        l.door = d
        return l
    }

    init(addr: String, pin: String) throws {
        guard let i = addr.lastIndex(of: ":"), let p = UInt16(addr[addr.index(after: i)...]) else { throw Oops("bad address") }
        let tls = NWProtocolTLS.Options(), s = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(s, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(s, "bluetail/1")
        sec_protocol_options_set_verify_block(s, { _, trust, done in
            let t = sec_trust_copy_ref(trust).takeRetainedValue()
            let leaf = (SecTrustCopyCertificateChain(t) as? [SecCertificate])?.first
            done(leaf.map { Data(SHA256.hash(data: SecCertificateCopyData($0) as Data)).b64u == pin } ?? false)
        }, q)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true; tcp.connectionTimeout = 8; tcp.enableKeepalive = true; tcp.keepaliveIdle = 15; tcp.keepaliveInterval = 5; tcp.keepaliveCount = 3
        let par = NWParameters(tls: tls, tcp: tcp)
        par.serviceClass = .interactiveVideo
        c = NWConnection(host: NWEndpoint.Host(String(addr[..<i])), port: NWEndpoint.Port(rawValue: p)!, using: par)
    }

    func open() async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            var done = false
            let end = { (e: Error?) in if !done { done = true; if let e { k.resume(throwing: e) } else { k.resume() } } }
            c.stateUpdateHandler = { [weak self] s in
                switch s {
                case .ready: end(nil)
                case .failed(let e): 
                    if case .tls = e { end(Oops(String(localized: "This is not the computer you paired. Do not continue."))) } else { end(Oops(String(localized: "It does not answer. Is Tailscale on?"))) }
                    self?.finish()
                case .cancelled: end(Oops(String(localized: "It does not answer. Is Tailscale on?"))); self?.finish()
                default: break
                }
            }
            c.start(queue: q)
            q.asyncAfter(deadline: .now() + 9) { [weak self] in if !done { self?.c.cancel() } }
        }
        guard let m = c.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { throw Oops("no TLS") }
        let label = "EXPORTER-bluetail-1"
        guard let s = label.withCString({ sec_protocol_metadata_create_secret(m.securityProtocolMetadata, label.utf8.count, $0, 32) }) else { throw Oops("no TLS exporter") }
        ekm = Data(s as DispatchData).b64u
        hello = try await readJSON()
    }

    private func finish() { if !closed { closed = true; door?.close(); onClose?(); onClose = nil } }
    func close() { c.cancel() }

    private func take(_ n: Int) async throws -> Data {
        if n == 0 { return Data() }
        return try await withCheckedThrowingContinuation { k in
            c.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, e in
                if let d, d.count == n { k.resume(returning: d) } else { k.resume(throwing: e ?? Oops(String(localized: "The connection closed."))) }
            }
        }
    }

    func read() async throws -> (UInt8, Data) {
        let h = try await take(5), n = Int(h.u32(0))
        guard n >= 1, n <= 24 << 20 else { throw Oops("bad frame") }
        return (h[h.startIndex + 4], try await take(n - 1))
    }

    func readJSON() async throws -> J {
        let (_, b) = try await read()
        let j = (try? JSONSerialization.jsonObject(with: b)) as? J ?? [:]
        if let e = j["err"] as? String { throw Refused(m: e) }
        return j
    }

    func send(_ t: UInt8, _ b: Data) {
        var d = Data(capacity: b.count + 5)
        d.be(UInt32(b.count + 1)); d.append(t); d.append(b)
        c.send(content: d, completion: .contentProcessed { [weak self] e in if e != nil { self?.c.cancel() } })
    }

    func send(_ j: J) { if let d = try? JSONSerialization.data(withJSONObject: j) { send(1, d) } }
    var host: String { hello["host"] as? String ?? "" }
    var nonce: String { hello["nonce"] as? String ?? "" }
}
