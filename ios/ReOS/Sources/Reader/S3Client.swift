import CryptoKit
import Foundation

/// Where the library lives. The secret is kept in the Keychain, not here.
struct S3Settings: Equatable, Sendable {
    var endpoint: String
    var region: String
    var bucket: String
    var accessKeyId: String

    /// us-west-004 out of s3.us-west-004.backblazeb2.com; us-east-1 when unknown.
    var resolvedRegion: String {
        if !region.isEmpty { return region }
        let parts = (URL(string: Self.normalize(endpoint))?.host ?? "").split(separator: ".")
        if let i = parts.firstIndex(of: "s3"), parts.count > i + 2, parts.count > 3 { return String(parts[i + 1]) }
        if parts.suffix(2) == ["cloudflarestorage", "com"] { return "auto" }
        return "us-east-1"
    }

    static func normalize(_ endpoint: String) -> String {
        var s = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s.contains("://") ? s : "https://\(s)"
    }
}

struct S3Object: Codable, Equatable, Sendable {
    var size: Int
    var etag: String
    var modified: String
}

enum S3Error: LocalizedError {
    case badEndpoint, badResponse
    case http(Int, code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .badEndpoint: return "That endpoint isn't a valid address."
        case .badResponse: return "The storage service sent an unexpected answer."
        case .http(let status, let code, let message):
            switch code {
            case "SignatureDoesNotMatch": return "The application key doesn't match the key ID."
            case "InvalidAccessKeyId": return "The storage service doesn't know this key ID."
            case "NoSuchBucket": return "There is no bucket with that name."
            case "AccessDenied": return "This key isn't allowed to read the bucket."
            default: return message.isEmpty ? "The storage service answered with error \(status)." : message
            }
        }
    }
}

/// Read-only S3 client (SigV4): list and download. It has no write calls on
/// purpose, so the iPad app can't change the library whatever the key allows.
struct S3Client: Sendable {
    let settings: S3Settings
    let secret: String
    private let base: URL
    private let host: String

    init(settings: S3Settings, secret: String) throws {
        guard let url = URL(string: S3Settings.normalize(settings.endpoint)), let h = url.host,
              ["https", "http"].contains(url.scheme ?? "") else { throw S3Error.badEndpoint }
        self.settings = settings
        self.secret = secret
        base = url
        host = url.port.map { "\(h):\($0)" } ?? h
    }

    func list(prefix: String = "", limit: Int? = nil) async throws -> [String: S3Object] {
        var out: [String: S3Object] = [:]
        var token: String?
        repeat {
            var query = ["list-type": "2", "max-keys": String(limit ?? 1000)]
            if !prefix.isEmpty { query["prefix"] = prefix }
            if let token { query["continuation-token"] = token }
            let (data, response) = try await URLSession.shared.data(for: request(key: nil, query: query))
            try Self.check(response, body: data)
            let page = ListParser.parse(data)
            guard page.valid else { throw S3Error.badResponse }
            out.merge(page.objects) { $1 }
            token = limit == nil ? page.next : nil
        } while token != nil
        return out
    }

    /// Downloads to a temporary file the caller must move.
    func download(_ key: String) async throws -> URL {
        let (url, response) = try await URLSession.shared.download(for: request(key: key, query: [:]))
        do {
            let failed = (response as? HTTPURLResponse).map { !(200..<300).contains($0.statusCode) } ?? true
            try Self.check(response, body: failed ? (try? Data(contentsOf: url)) ?? Data() : Data())
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return url
    }

    private static func check(_ response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw S3Error.badResponse }
        guard !(200..<300).contains(http.statusCode) else { return }
        let text = String(decoding: body.prefix(4000), as: UTF8.self)
        func tag(_ name: String) -> String {
            guard let a = text.range(of: "<\(name)>"), let b = text.range(of: "</\(name)>"),
                  a.upperBound <= b.lowerBound else { return "" }
            return String(text[a.upperBound..<b.lowerBound])
        }
        throw S3Error.http(http.statusCode, code: tag("Code"), message: tag("Message"))
    }

    // MARK: Signing

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static func encode(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s }
    private static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 { bytes.map { String(format: "%02x", $0) }.joined() }

    private func request(key: String?, query: [String: String]) throws -> URLRequest {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = f.string(from: Date()), day = String(stamp.prefix(8))
        let region = settings.resolvedRegion

        let path = "/" + ([settings.bucket] + (key?.components(separatedBy: "/") ?? [])).map(Self.encode).joined(separator: "/")
        let queryString = query.sorted { $0.key < $1.key }.map { "\(Self.encode($0.key))=\(Self.encode($0.value))" }.joined(separator: "&")
        let payload = Self.hex(SHA256.hash(data: Data()))
        let signed = "host;x-amz-content-sha256;x-amz-date"
        let canonical = "GET\n\(path)\n\(queryString)\nhost:\(host)\nx-amz-content-sha256:\(payload)\nx-amz-date:\(stamp)\n\n\(signed)\n\(payload)"
        let scope = "\(day)/\(region)/s3/aws4_request"
        let toSign = "AWS4-HMAC-SHA256\n\(stamp)\n\(scope)\n\(Self.hex(SHA256.hash(data: Data(canonical.utf8))))"
        var signingKey = Data("AWS4\(secret)".utf8)
        for part in [day, region, "s3", "aws4_request"] {
            signingKey = Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: SymmetricKey(data: signingKey)))
        }
        let signature = Self.hex(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: SymmetricKey(data: signingKey)))

        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw S3Error.badEndpoint }
        parts.percentEncodedPath = path
        parts.percentEncodedQuery = queryString.isEmpty ? nil : queryString
        guard let url = parts.url else { throw S3Error.badEndpoint }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(stamp, forHTTPHeaderField: "x-amz-date")
        request.setValue(payload, forHTTPHeaderField: "x-amz-content-sha256")
        request.setValue("AWS4-HMAC-SHA256 Credential=\(settings.accessKeyId)/\(scope), SignedHeaders=\(signed), Signature=\(signature)",
                         forHTTPHeaderField: "Authorization")
        return request
    }
}

private final class ListParser: NSObject, XMLParserDelegate {
    var objects: [String: S3Object] = [:]
    var next: String?
    var valid = false
    private var text = "", key = "", object = S3Object(size: 0, etag: "", modified: "")

    static func parse(_ data: Data) -> ListParser {
        let out = ListParser(), parser = XMLParser(data: data)
        parser.delegate = out
        if !parser.parse() { out.valid = false }
        return out
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        text = ""
        if name == "ListBucketResult" { valid = true }
        if name == "Contents" { key = ""; object = S3Object(size: 0, etag: "", modified: "") }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "Key": key = text
        case "Size": object.size = Int(text) ?? 0
        case "ETag": object.etag = text.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        case "LastModified": object.modified = text
        case "Contents": if !key.isEmpty { objects[key] = object }
        case "NextContinuationToken": next = text.isEmpty ? nil : text
        default: break
        }
    }
}

/// The application key, in the Keychain of this device only.
enum Keychain {
    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "ai.relari.reos.s3", kSecAttrAccount: account]
    }

    static func read(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func write(_ secret: String, account: String) -> Bool {
        SecItemDelete(query(account) as CFDictionary)
        var q = query(account)
        q[kSecValueData] = Data(secret.utf8)
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}
