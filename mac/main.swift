// What's for Dinner — native macOS shell.
// Hosts the web UI in a WKWebView, saves data to Application Support,
// and talks to the Kroger API (secrets and tokens live in the Keychain).

import Cocoa
import WebKit
import Network
import Security
import UniformTypeIdentifiers
import CoreImage
import SystemConfiguration

// MARK: - Storage

enum Store {
    static let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhatsForDinner", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()
    static var dataURL: URL { dir.appendingPathComponent("data.json") }

    /// Bumped on every save so the Mac window and phones can tell when to reload.
    nonisolated(unsafe) static var rev = Int(Date().timeIntervalSince1970)

    static func load() -> String? { try? String(contentsOf: dataURL, encoding: .utf8) }

    static func save(_ s: String) throws {
        try s.write(to: dataURL, atomically: true, encoding: .utf8)
        rev += 1
    }

    /// Keep one copy of each day's data so a bad save can be undone by hand.
    static func dailyBackup() {
        guard FileManager.default.fileExists(atPath: dataURL.path) else { return }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let backups = dir.appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let dest = backups.appendingPathComponent("data-\(f.string(from: Date())).json")
        if !FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.copyItem(at: dataURL, to: dest)
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in files.dropFirst(14) { try? FileManager.default.removeItem(at: old) }
    }
}

enum Keychain {
    static let service = "com.whatsfordinner.kroger"

    static func get(_ account: String) -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func set(_ account: String, _ data: Data?) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
        guard let data else { return }
        var add = q
        add[kSecValueData as String] = data
        SecItemAdd(add as CFDictionary, nil)
    }

    static func getCodable<T: Decodable>(_ account: String, _ type: T.Type) -> T? {
        guard let d = get(account) else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }

    static func setCodable<T: Encodable>(_ account: String, _ value: T?) {
        set(account, value.flatMap { try? JSONEncoder().encode($0) })
    }
}

struct AppError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

func jsonString(_ obj: Any) -> String {
    guard let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) else { return "null" }
    return s
}

// MARK: - Kroger

struct KrogerConfig: Codable { var clientId: String; var clientSecret: String; var redirectUri: String }
struct Token: Codable { var access: String; var refresh: String?; var expires: Double }

@MainActor
final class Kroger {
    static let api = "https://api.kroger.com/v1"
    static let defaultRedirect = "http://localhost:8723/callback"

    var config: KrogerConfig? = Keychain.getCodable("config", KrogerConfig.self)
    var user: Token? = Keychain.getCodable("user", Token.self)
    var app: Token?

    private var pending: CheckedContinuation<String, Error>?
    private var listener: NWListener?
    private var timeout: Task<Void, Never>?
    private var state = ""

    var now: Double { Date().timeIntervalSince1970 }

    func status() -> [String: Any] {
        [
            "configured": config != nil,
            "connected": user != nil,
            "clientId": config?.clientId ?? "",
            "redirectUri": config?.redirectUri ?? Self.defaultRedirect,
        ]
    }

    func setConfig(clientId: String, clientSecret: String, redirectUri: String) throws {
        let id = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        var secret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let redirect = redirectUri.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultRedirect : redirectUri.trimmingCharacters(in: .whitespacesAndNewlines)
        if secret.isEmpty, let old = config, old.clientId == id { secret = old.clientSecret }
        guard !id.isEmpty, !secret.isEmpty else { throw AppError("Enter both the client ID and the client secret.") }
        config = KrogerConfig(clientId: id, clientSecret: secret, redirectUri: redirect)
        Keychain.setCodable("config", config)
        app = nil
    }

    func disconnect() {
        user = nil
        Keychain.setCodable("user", Optional<Token>.none)
    }

    func forget() {
        disconnect()
        config = nil; app = nil
        Keychain.setCodable("config", Optional<KrogerConfig>.none)
    }

    static func formEncode(_ d: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return d.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
    }

    static func snippet(_ d: Data) -> String {
        guard let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            return String(String(data: d, encoding: .utf8)?.prefix(160) ?? "")
        }
        if let s = j["error_description"] as? String { return s }
        if let e = j["errors"] as? [String: Any], let r = e["reason"] as? String { return r }
        if let e = j["error"] as? String { return e }
        return ""
    }

    private func token(_ body: [String: String]) async throws -> Token {
        guard let c = config else { throw AppError("Add your Kroger client ID and secret in Settings first.") }
        var req = URLRequest(url: URL(string: Self.api + "/connect/oauth2/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("Basic " + Data("\(c.clientId):\(c.clientSecret)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        req.httpBody = Data(Self.formEncode(body).utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let at = j["access_token"] as? String else {
            let why = Self.snippet(data)
            if code == 401 || code == 400 { throw AppError("Kroger didn't accept the client ID and secret (\(code)). \(why)") }
            throw AppError("Kroger sign-in failed (\(code)). \(why)")
        }
        let exp = (j["expires_in"] as? NSNumber)?.doubleValue ?? 1800
        return Token(access: at, refresh: j["refresh_token"] as? String, expires: now + exp - 60)
    }

    private func appToken() async throws -> String {
        if let t = app, t.expires > now { return t.access }
        let t = try await token(["grant_type": "client_credentials", "scope": "product.compact"])
        app = t
        return t.access
    }

    private func userToken() async throws -> String {
        guard let t = user else { throw AppError("Connect your Kroger account in Settings first.") }
        if t.expires > now { return t.access }
        guard let r = t.refresh else { disconnect(); throw AppError("Your Kroger sign-in expired. Connect again in Settings.") }
        do {
            var n = try await token(["grant_type": "refresh_token", "refresh_token": r])
            if n.refresh == nil { n.refresh = r }
            user = n
            Keychain.setCodable("user", n)
            return n.access
        } catch {
            disconnect()
            throw AppError("Your Kroger sign-in expired. Connect again in Settings.")
        }
    }

    private func call(_ method: String, _ path: String, query: [String: String] = [:], token: String, body: Data? = nil) async throws -> Data {
        var comps = URLComponents(string: Self.api + path)!
        if !query.isEmpty { comps.percentEncodedQuery = Self.formEncode(query) }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            if code == 401 { throw AppError("Kroger said this app isn't allowed to do that (401). \(Self.snippet(data))") }
            if code == 403 { throw AppError("Kroger refused the request (403). Check that your Kroger app has the Cart and Products APIs turned on. \(Self.snippet(data))") }
            throw AppError("Kroger returned an error (\(code)). \(Self.snippet(data))")
        }
        return data
    }

    func locations(zip: String) async throws -> String {
        let t = try await appToken()
        let d = try await call("GET", "/locations", query: ["filter.zipCode.near": zip, "filter.limit": "10"], token: t)
        return String(data: d, encoding: .utf8) ?? "{}"
    }

    func search(term: String, locationId: String) async throws -> String {
        let t = try await appToken()
        var q = ["filter.term": term, "filter.limit": "8"]
        if !locationId.isEmpty { q["filter.locationId"] = locationId }
        let d = try await call("GET", "/products", query: q, token: t)
        return String(data: d, encoding: .utf8) ?? "{}"
    }

    func addToCart(items: [[String: Any]], modality: String) async throws {
        let t = try await userToken()
        let clean: [[String: Any]] = items.compactMap { i in
            guard let upc = i["upc"] as? String else { return nil }
            let qty = max(1, (i["quantity"] as? NSNumber)?.intValue ?? 1)
            return ["upc": upc, "quantity": qty, "modality": modality == "DELIVERY" ? "DELIVERY" : "PICKUP"]
        }
        guard !clean.isEmpty else { return }
        let body = try JSONSerialization.data(withJSONObject: ["items": clean])
        _ = try await call("PUT", "/cart/add", token: t, body: body)
    }

    // OAuth: open Kroger's sign-in page in the default browser, and catch the
    // redirect on a short-lived listener bound to 127.0.0.1 only.
    func connect() async throws {
        guard let c = config else { throw AppError("Add your Kroger client ID and secret first.") }
        guard let redirect = URLComponents(string: c.redirectUri),
              redirect.scheme == "http",
              let host = redirect.host, host == "localhost" || host == "127.0.0.1",
              let port = redirect.port, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw AppError("The redirect URI must look like \(Self.defaultRedirect), and must match the one in your Kroger developer app.")
        }
        let path = redirect.path.isEmpty ? "/" : redirect.path
        state = UUID().uuidString

        let code: String = try await withCheckedThrowingContinuation { cont in
            if let p = pending { p.resume(throwing: AppError("Started a new sign-in.")) }
            pending = cont
            do {
                try startListener(port: nwPort, path: path)
            } catch {
                finish(.failure(AppError("Couldn't listen on port \(port) for Kroger's reply: \(error.localizedDescription)")))
                return
            }
            var comps = URLComponents(string: Self.api + "/connect/oauth2/authorize")!
            comps.percentEncodedQuery = Self.formEncode([
                "scope": "cart.basic:write profile.compact product.compact",
                "response_type": "code",
                "client_id": c.clientId,
                "redirect_uri": c.redirectUri,
                "state": state,
            ])
            NSWorkspace.shared.open(comps.url!)
            timeout?.cancel()
            timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300 * 1_000_000_000)
                if Task.isCancelled { return }
                self?.finish(.failure(AppError("Timed out waiting for the Kroger sign-in. Try Connect again.")))
            }
        }
        let t = try await token(["grant_type": "authorization_code", "code": code, "redirect_uri": c.redirectUri])
        user = t
        Keychain.setCodable("user", t)
    }

    private func finish(_ r: Result<String, Error>) {
        timeout?.cancel(); timeout = nil
        listener?.cancel(); listener = nil
        guard let p = pending else { return }
        pending = nil
        p.resume(with: r)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func startListener(port: NWEndpoint.Port, path: String) throws {
        listener?.cancel()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params)
        let expected = state
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .main)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 32768) { data, _, _, _ in
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let first = text.components(separatedBy: "\r\n").first ?? ""
                let parts = first.split(separator: " ")
                var result: Result<String, Error>?
                var title = "Not found"
                var msg = ""
                var status = "404 Not Found"
                if parts.count >= 2, let u = URLComponents(string: "http://localhost" + parts[1]), u.path == path {
                    status = "200 OK"
                    var q: [String: String] = [:]
                    for item in u.queryItems ?? [] { q[item.name] = item.value ?? "" }
                    if let err = q["error"] {
                        result = .failure(AppError("Kroger sign-in was cancelled (\(q["error_description"] ?? err))."))
                        title = "Sign-in cancelled"; msg = "You can close this tab and try again from the app."
                    } else if q["state"] != expected {
                        result = .failure(AppError("The Kroger sign-in reply didn't match. Try Connect again."))
                        title = "Something didn't match"; msg = "Close this tab and press Connect again in the app."
                    } else if let code = q["code"], !code.isEmpty {
                        result = .success(code)
                        title = "Kroger is connected"; msg = "You can close this tab and go back to What's for Dinner."
                    }
                }
                let html = """
                <!doctype html><meta charset="utf-8"><title>\(title)</title>
                <body style="font:18px -apple-system,system-ui;background:#e6eee0;color:#17301f;display:grid;place-items:center;height:90vh;margin:0">
                <div style="text-align:center"><h1 style="font-size:28px">\(title)</h1><p>\(msg)</p></div></body>
                """
                let body = Data(html.utf8)
                let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
                if let result {
                    Task { @MainActor in self?.finish(result) }
                }
            }
        }
        l.start(queue: .main)
        listener = l
    }
}

// MARK: - JS bridge

@MainActor
final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
    let kroger = Kroger()
    weak var window: NSWindow?
    var lan: LANServer?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else {
            replyHandler(jsonString(["error": "Bad message"]), nil); return
        }
        let argStr = body["args"] as? String ?? "{}"
        let args = ((try? JSONSerialization.jsonObject(with: Data(argStr.utf8))) as? [String: Any]) ?? [:]
        Task { @MainActor in
            do {
                replyHandler(try await self.handle(cmd, args), nil)
            } catch {
                replyHandler(jsonString(["error": error.localizedDescription]), nil)
            }
        }
    }

    func handle(_ cmd: String, _ a: [String: Any]) async throws -> String {
        let s = { (k: String) in (a[k] as? String) ?? "" }
        switch cmd {
        case "load":
            return jsonString(["data": Store.load().map { $0 as Any } ?? NSNull(), "rev": Store.rev])
        case "save":
            try Store.save(s("data"))
            return jsonString(["ok": true, "rev": Store.rev])
        case "rev":
            return jsonString(["rev": Store.rev])
        case "server.info":
            return jsonString(lan?.info() ?? ["error": "The phone server isn't running."])
        case "export":
            let p = NSSavePanel()
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
            p.nameFieldStringValue = "whats-for-dinner-backup-\(f.string(from: Date())).json"
            p.allowedContentTypes = [.json]
            guard p.runModal() == .OK, let u = p.url else { return jsonString(["saved": false]) }
            try s("data").write(to: u, atomically: true, encoding: .utf8)
            return jsonString(["saved": true])
        case "import":
            let p = NSOpenPanel()
            p.allowedContentTypes = [.json]
            p.allowsMultipleSelection = false
            guard p.runModal() == .OK, let u = p.url else { return jsonString(["data": NSNull()]) }
            return jsonString(["data": try String(contentsOf: u, encoding: .utf8)])
        case "open":
            guard let u = URL(string: s("url")), u.scheme == "https" else { throw AppError("Can only open https links.") }
            NSWorkspace.shared.open(u)
            return jsonString(["ok": true])
        case "kroger.status":
            return jsonString(kroger.status())
        case "kroger.setCreds":
            try kroger.setConfig(clientId: s("clientId"), clientSecret: s("clientSecret"), redirectUri: s("redirectUri"))
            return jsonString(kroger.status())
        case "kroger.connect":
            try await kroger.connect()
            return jsonString(kroger.status())
        case "kroger.disconnect":
            kroger.disconnect()
            return jsonString(kroger.status())
        case "kroger.forget":
            kroger.forget()
            return jsonString(kroger.status())
        case "kroger.locations":
            let zip = s("zip").filter(\.isNumber)
            guard zip.count == 5 else { throw AppError("Enter a 5-digit ZIP code.") }
            return try await kroger.locations(zip: zip)
        case "kroger.search":
            let term = s("term").trimmingCharacters(in: .whitespaces)
            guard term.count >= 3 else { throw AppError("Search needs at least 3 letters.") }
            return try await kroger.search(term: term, locationId: s("locationId"))
        case "kroger.cart":
            try await kroger.addToCart(items: (a["items"] as? [[String: Any]]) ?? [], modality: s("modality"))
            return jsonString(["ok": true])
        default:
            throw AppError("Unknown command \(cmd)")
        }
    }
}

// MARK: - Local network server (for phones on the same Wi-Fi)

@MainActor
final class LANServer {
    static let port: UInt16 = 8724
    /// What a phone may ask for. Kroger keys, sign-in, and file dialogs stay on the Mac.
    static let allowed: Set<String> = ["load", "save", "rev", "kroger.status", "kroger.locations", "kroger.search", "kroger.cart", "open"]

    let bridge: Bridge
    let root: URL
    private var listener: NWListener?
    private(set) var failure: String?

    init(bridge: Bridge, root: URL) { self.bridge = bridge; self.root = root.standardizedFileURL }

    func start() {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
            l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.accept(c) } }
            l.stateUpdateHandler = { [weak self] st in
                if case .failed(let e) = st { MainActor.assumeIsolated { self?.failure = "Couldn't open port \(Self.port): \(e.localizedDescription)" } }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            failure = "Couldn't open port \(Self.port): \(error.localizedDescription)"
        }
    }

    // MARK: addresses

    static func localHostName() -> String? {
        guard let n = SCDynamicStoreCopyLocalHostName(nil) as String? else { return nil }
        return n + ".local"
    }

    static func ipv4Addresses() -> [String] {
        var out: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let i = p {
            let flags = Int32(i.pointee.ifa_flags)
            let name = String(cString: i.pointee.ifa_name)
            if let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
               flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, name.hasPrefix("en") {
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(a, socklen_t(a.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: buf)
                    if isPrivate(ip) { out.append(ip) }
                }
            }
            p = i.pointee.ifa_next
        }
        return out
    }

    static func isPrivate(_ ip: String) -> Bool {
        var h = ip.lowercased()
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
        if h.hasPrefix("::ffff:") { h = String(h.dropFirst(7)) }
        if h == "::1" || h.hasPrefix("fe80:") || h.hasPrefix("fc") || h.hasPrefix("fd") { return true }
        let o = h.split(separator: ".").compactMap { Int($0) }
        guard o.count == 4 else { return false }
        return o[0] == 10 || o[0] == 127 || (o[0] == 192 && o[1] == 168) || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 169 && o[1] == 254)
    }

    func info() -> [String: Any] {
        let ips = Self.ipv4Addresses()
        var urls = ips.map { "http://\($0):\(Self.port)" }
        if let h = Self.localHostName() { urls.append("http://\(h):\(Self.port)") }
        var out: [String: Any] = ["urls": urls, "running": listener != nil && failure == nil]
        if let failure { out["error"] = failure }
        if let first = urls.first, let qr = Self.qr(first) { out["qr"] = qr }
        return out
    }

    static func qr(_ text: String) -> String? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let img = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSBitmapImageRep(ciImage: img)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    // MARK: HTTP

    struct Request { var method: String; var path: String; var headers: [String: String]; var body: Data }

    private func accept(_ c: NWConnection) {
        var remote = ""
        if case .hostPort(let host, _) = c.endpoint { remote = "\(host)" }
        guard Self.isPrivate(remote) else { c.cancel(); return }
        c.start(queue: .main)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            MainActor.assumeIsolated {
                guard let self else { c.cancel(); return }
                var b = buf
                if let data { b.append(data) }
                if b.count > 8_000_000 { self.send(c, 413, "text/plain", Data("Too large".utf8)); return }
                if let req = Self.parse(b) { Task { @MainActor in await self.respond(c, req) } }
                else if done || err != nil { c.cancel() }
                else { self.read(c, b) }
            }
        }
    }

    static func parse(_ b: Data) -> Request? {
        guard let end = b.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: b[b.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            guard let i = l.firstIndex(of: ":") else { continue }
            headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        let len = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard b.count - (bodyStart - b.startIndex) >= len else { return nil }
        let body = b.subdata(in: bodyStart..<(bodyStart + len))
        let target = String(first[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        return Request(method: String(first[0]), path: path.removingPercentEncoding ?? path, headers: headers, body: body)
    }

    /// Only answer to addresses a person would type on the home network, which blocks DNS-rebinding tricks.
    static func hostOK(_ host: String?) -> Bool {
        guard var h = host?.lowercased(), !h.isEmpty else { return false }
        if h.hasPrefix("[") { return isPrivate(String(h.dropFirst().prefix { $0 != "]" })) }
        if let colon = h.lastIndex(of: ":") { h = String(h[..<colon]) }
        return h.hasSuffix(".local") || h == "localhost" || isPrivate(h)
    }

    private func respond(_ c: NWConnection, _ r: Request) async {
        guard Self.hostOK(r.headers["host"]) else { send(c, 403, "text/plain", Data("Forbidden".utf8)); return }
        if r.path.hasPrefix("/api/") {
            let cmd = String(r.path.dropFirst(5))
            // The custom header forces browsers to ask first, so other web pages can't post here.
            guard r.method == "POST", r.headers["x-wfd"] == "1", Self.allowed.contains(cmd) else {
                send(c, 403, "application/json", Data(jsonString(["error": "Not allowed from the phone."]).utf8)); return
            }
            if cmd == "open" { send(c, 200, "application/json", Data(jsonString(["ok": true]).utf8)); return }
            let args = ((try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any]) ?? [:]
            let out: String
            do { out = try await bridge.handle(cmd, args) } catch { out = jsonString(["error": error.localizedDescription]) }
            send(c, 200, "application/json", Data(out.utf8))
            return
        }
        guard r.method == "GET" || r.method == "HEAD" else { send(c, 405, "text/plain", Data()); return }
        let rel = r.path == "/" ? "index.html" : String(r.path.drop { $0 == "/" })
        let file = root.appendingPathComponent(rel).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: file) else {
            send(c, 404, "text/plain", Data("Not found".utf8)); return
        }
        let types = ["html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "css": "text/css; charset=utf-8",
                     "json": "application/json", "webmanifest": "application/manifest+json", "png": "image/png", "svg": "image/svg+xml"]
        send(c, 200, types[file.pathExtension] ?? "application/octet-stream", r.method == "HEAD" ? Data() : data)
    }

    private func send(_ c: NWConnection, _ code: Int, _ type: String, _ body: Data) {
        let reason = [200: "OK", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large"][code] ?? "Error"
        let head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-cache\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate {
    var window: NSWindow!
    var web: WKWebView!
    let bridge = Bridge()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Store.dailyBackup()
        buildMenu()
        MainActor.assumeIsolated { Updater.shared.start() }

        let cfg = WKWebViewConfiguration()
        cfg.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: "native")
        web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.isInspectable = true
        web.setValue(false, forKey: "drawsBackground")

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "What's for Dinner"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 720, height: 560)
        window.contentView = web
        window.center()
        window.setFrameAutosaveName("MainWindow")
        bridge.window = window
        window.makeKeyAndOrderFront(nil)

        let dir = Bundle.main.resourceURL!.appendingPathComponent("web", isDirectory: true)
        web.loadFileURL(dir.appendingPathComponent("index.html"), allowingReadAccessTo: dir)
        NSApp.activate(ignoringOtherApps: true)

        let lan = LANServer(bridge: bridge, root: dir)
        lan.start()
        bridge.lan = lan
    }

    // Closing the window keeps the app (and the phone server) running; click the Dock icon to bring it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window.makeKeyAndOrderFront(nil) }
        return true
    }

    // Give the page a moment to write any unsaved change before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let web else { return .terminateNow }
        web.evaluateJavaScript("window.flushNow && window.flushNow()") { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    // Keep the app on its own files; send web links to the browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.isFileURL || url.scheme == "about" { decisionHandler(.allow); return }
        if action.navigationType == .linkActivated, url.scheme == "https" { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, url.scheme == "https" { NSWorkspace.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        let a = NSAlert(); a.messageText = message; a.addButton(withTitle: "OK")
        a.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        let a = NSAlert(); a.messageText = message
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { r in completionHandler(r == .alertFirstButtonReturn) }
    }

    @objc func reloadPage(_ sender: Any?) { web.reload() }

    func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About What's for Dinner", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        let updates = appMenu.addItem(withTitle: "Check for Updates…", action: #selector(Updater.checkForUpdates(_:)), keyEquivalent: "")
        updates.target = MainActor.assumeIsolated { Updater.shared }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide What's for Dinner", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit What's for Dinner", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Reload", action: #selector(reloadPage(_:)), keyEquivalent: "r")
        viewItem.submenu = view

        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winItem.submenu = win
        NSApp.windowsMenu = win

        NSApp.mainMenu = main
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
