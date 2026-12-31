import Foundation

/// A file or folder in Google Drive (the subset of fields we ask for).
struct DriveFile: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let mimeType: String
    let parents: [String]?
    let modifiedTime: String?

    var isFolder: Bool { mimeType == DriveClient.folderMime }
}

enum DriveError: LocalizedError {
    case http(Int, String)
    case badResponse
    case missingUploadURL

    var errorDescription: String? {
        switch self {
        case .http(let code, let body):
            if code == 401 { return "Google sign-in expired. Sign in again." }
            if code == 403 { return "Google Drive refused the request (403). \(DriveError.message(body))" }
            return "Google Drive error \(code). \(DriveError.message(body))"
        case .badResponse: return "Unexpected response from Google Drive."
        case .missingUploadURL: return "Google Drive did not start the upload."
        }
    }

    /// The human-readable message out of a Drive JSON error body.
    private static func message(_ body: String) -> String {
        struct Envelope: Decodable { struct E: Decodable { let message: String? }; let error: E? }
        if let data = body.data(using: .utf8),
           let env = try? JSONDecoder().decode(Envelope.self, from: data),
           let msg = env.error?.message { return msg }
        return String(body.prefix(200))
    }
}

/// Minimal Google Drive v3 REST client: list, read, create folders, upload
/// and update files. Every request asks `token` for a fresh access token.
final class DriveClient: @unchecked Sendable {
    static let folderMime = "application/vnd.google-apps.folder"
    private static let api = "https://www.googleapis.com/drive/v3/files"
    private static let uploadApi = "https://www.googleapis.com/upload/drive/v3/files"
    private static let fileFields = "id,name,mimeType,parents,modifiedTime"

    private let token: @Sendable () async throws -> String
    private let session = URLSession.shared

    init(token: @escaping @Sendable () async throws -> String) {
        self.token = token
    }

    // MARK: Queries

    /// Quote a value for a Drive query string.
    static func quote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return "'\(escaped)'"
    }

    /// All files matching a Drive query, following pagination.
    func list(_ query: String) async throws -> [DriveFile] {
        struct Page: Decodable { let files: [DriveFile]; let nextPageToken: String? }
        var out: [DriveFile] = []
        var pageToken: String?
        repeat {
            var params = [
                "q": query,
                "fields": "nextPageToken,files(\(Self.fileFields))",
                "pageSize": "1000",
                "spaces": "drive"
            ]
            if let pageToken { params["pageToken"] = pageToken }
            let (data, _) = try await send(url(Self.api, params))
            let page = try JSONDecoder().decode(Page.self, from: data)
            out += page.files
            pageToken = page.nextPageToken
        } while pageToken != nil
        return out
    }

    func children(of folderId: String, foldersOnly: Bool = false) async throws -> [DriveFile] {
        var q = "\(Self.quote(folderId)) in parents and trashed = false"
        if foldersOnly { q += " and mimeType = \(Self.quote(Self.folderMime))" }
        return try await list(q)
    }

    func child(named name: String, in folderId: String) async throws -> DriveFile? {
        let q = "\(Self.quote(folderId)) in parents and name = \(Self.quote(name)) and trashed = false"
        return try await list(q).first
    }

    func get(_ id: String) async throws -> DriveFile {
        let (data, _) = try await send(url("\(Self.api)/\(id)", ["fields": Self.fileFields]))
        return try JSONDecoder().decode(DriveFile.self, from: data)
    }

    func download(_ id: String) async throws -> Data {
        let (data, _) = try await send(url("\(Self.api)/\(id)", ["alt": "media"]))
        return data
    }

    // MARK: Writes

    func createFolder(named name: String, in parentId: String) async throws -> DriveFile {
        let body = try JSONSerialization.data(withJSONObject: [
            "name": name, "mimeType": Self.folderMime, "parents": [parentId]
        ])
        let (data, _) = try await send(
            url(Self.api, ["fields": Self.fileFields]),
            method: "POST", body: body, contentType: "application/json; charset=UTF-8")
        return try JSONDecoder().decode(DriveFile.self, from: data)
    }

    /// The named subfolder, created when missing.
    func ensureFolder(named name: String, in parentId: String) async throws -> DriveFile {
        if let existing = try await child(named: name, in: parentId), existing.isFolder { return existing }
        return try await createFolder(named: name, in: parentId)
    }

    /// Upload a new file (resumable upload, so large PDFs work too).
    func upload(name: String, in parentId: String, data: Data, mimeType: String) async throws -> DriveFile {
        let meta = try JSONSerialization.data(withJSONObject: [
            "name": name, "parents": [parentId], "mimeType": mimeType
        ])
        let (_, start) = try await send(
            url(Self.uploadApi, ["uploadType": "resumable", "fields": Self.fileFields]),
            method: "POST", body: meta, contentType: "application/json; charset=UTF-8",
            headers: ["X-Upload-Content-Type": mimeType, "X-Upload-Content-Length": String(data.count)])
        guard let location = start.value(forHTTPHeaderField: "Location"),
              let uploadURL = URL(string: location) else { throw DriveError.missingUploadURL }
        let (body, _) = try await send(uploadURL, method: "PUT", body: data, contentType: mimeType)
        return try JSONDecoder().decode(DriveFile.self, from: body)
    }

    /// Replace the contents of an existing file.
    func update(_ id: String, data: Data, mimeType: String) async throws {
        _ = try await send(
            url("\(Self.uploadApi)/\(id)", ["uploadType": "media", "fields": "id"]),
            method: "PATCH", body: data, contentType: mimeType)
    }

    /// Move a file or folder to the trash (recoverable from Drive for 30 days).
    func trash(_ id: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["trashed": true])
        _ = try await send(url("\(Self.api)/\(id)", ["fields": "id"]),
                           method: "PATCH", body: body, contentType: "application/json; charset=UTF-8")
    }

    // MARK: HTTP

    private func url(_ base: String, _ params: [String: String]) -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let query = params
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
        return URL(string: "\(base)?\(query)")!
    }

    @discardableResult
    private func send(_ url: URL, method: String = "GET", body: Data? = nil,
                      contentType: String? = nil, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (key, value) in headers { req.setValue(value, forHTTPHeaderField: key) }
        req.httpBody = body
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw DriveError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw DriveError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return (data, http)
    }
}
