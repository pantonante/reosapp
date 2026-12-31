import Foundation

/// The library on the iPad: a read-only copy of the bucket. Text files
/// (metadata, summaries, notes, highlights) are always downloaded; PDFs and
/// figures when opened, or all of them with "Whole library".
@MainActor
final class ReaderStore: ObservableObject {
    @Published private(set) var settings: S3Settings?
    @Published private(set) var snapshot = ReaderSnapshot()
    @Published private(set) var syncing = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var syncError: String?
    /// PDFs and figures still to fetch for "Whole library".
    @Published private(set) var pendingFiles = 0
    /// Goes up whenever files changed, so open documents reload.
    @Published private(set) var revision = 0
    @Published var keepAllOffline: Bool {
        didSet {
            defaults.set(keepAllOffline, forKey: "reader.keepAll")
            if keepAllOffline { fetchEverything() } else { bulk?.cancel(); bulk = nil; pendingFiles = 0 }
        }
    }

    private struct Index: Codable {
        var remote: [String: S3Object] = [:]
        /// ETag of each file on this iPad.
        var local: [String: String] = [:]
    }

    private var index = Index()
    private var client: S3Client?
    private var downloads: [String: Task<URL, Error>] = [:]
    private var bulk: Task<Void, Never>?
    private var generation = 0
    private let defaults = UserDefaults.standard
    let root: URL
    private let indexFile: URL

    init() {
        #if DEBUG
        Self.prepareForTests()
        #endif
        var support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Library", isDirectory: true)
        root = support.appendingPathComponent("files", isDirectory: true)
        indexFile = support.appendingPathComponent("index.json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // It can all be downloaded again, so keep it out of iCloud backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? support.setResourceValues(values)

        keepAllOffline = defaults.bool(forKey: "reader.keepAll")
        lastSync = defaults.object(forKey: "reader.lastSync") as? Date
        guard let endpoint = defaults.string(forKey: "reader.endpoint"), let bucket = defaults.string(forKey: "reader.bucket"),
              let keyId = defaults.string(forKey: "reader.keyId") else { return }
        let saved = S3Settings(endpoint: endpoint, region: defaults.string(forKey: "reader.region") ?? "", bucket: bucket, accessKeyId: keyId)
        guard let secret = Keychain.read(keyId), let c = try? S3Client(settings: saved, secret: secret) else { return }
        settings = saved
        client = c
        if let data = try? Data(contentsOf: indexFile), let saved = try? JSONDecoder().decode(Index.self, from: data) { index = saved }
        snapshot = .build(root: root, objects: index.remote)
    }

    #if DEBUG
    /// UI tests (ReOSUITests) start from a clean app already connected to
    /// test/fake_s3.py, and can cut the connection. Not in release builds.
    private static func prepareForTests() {
        let env = ProcessInfo.processInfo.environment, defaults = UserDefaults.standard
        if env["REOS_TEST_RESET"] != nil {
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("reader.") { defaults.removeObject(forKey: key) }
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            for folder in ["Library", "Ink"] { try? FileManager.default.removeItem(at: support.appendingPathComponent(folder)) }
        }
        if let endpoint = env["REOS_TEST_ENDPOINT"] {
            defaults.set(endpoint, forKey: "reader.endpoint")
            defaults.set("reos", forKey: "reader.bucket")
            defaults.set("test-key", forKey: "reader.keyId")
            Keychain.write("test-secret", account: "test-key")
        }
    }
    #endif

    // MARK: Connecting

    /// Checks the details against the bucket, then saves them.
    func connect(_ new: S3Settings, secret: String) async throws {
        let c = try S3Client(settings: new, secret: secret)
        guard try await !c.list(prefix: "threads/", limit: 1).isEmpty else {
            throw ReaderError("That bucket has no Re:OS library in it.")
        }
        guard Keychain.write(secret, account: new.accessKeyId) else {
            throw ReaderError("The iPad couldn't store the key in its Keychain.")
        }
        generation += 1
        bulk?.cancel()
        downloads.values.forEach { $0.cancel() }
        downloads = [:]
        let sameLibrary = settings?.bucket == new.bucket && settings?.endpoint == new.endpoint
        if !sameLibrary {
            // Only the downloaded copy goes. Pen notes are stored elsewhere.
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            index = Index()
            snapshot = ReaderSnapshot()
            saveIndex()
        }
        defaults.set(new.endpoint, forKey: "reader.endpoint")
        defaults.set(new.region, forKey: "reader.region")
        defaults.set(new.bucket, forKey: "reader.bucket")
        defaults.set(new.accessKeyId, forKey: "reader.keyId")
        client = c
        settings = new
        syncing = false
        Task { await sync() }
    }

    // MARK: Syncing

    /// Small files that are always kept on the iPad. Chats are left out.
    nonisolated private static func isText(_ key: String) -> Bool {
        guard key.hasPrefix("threads/"), !key.contains("/chats/") else { return false }
        return key.hasSuffix("/meta.json") || key.hasSuffix("/highlights.json") || key.hasSuffix(".md")
    }

    nonisolated private static func isMedia(_ key: String) -> Bool {
        key.hasPrefix("threads/") && (key.hasSuffix("/paper.pdf") || key.contains("/figures/") || key.contains("/notes/media/"))
    }

    /// Keys become file paths, so refuse anything that could leave the folder.
    nonisolated private static func isSafe(_ key: String) -> Bool {
        !key.components(separatedBy: "/").contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// Pull to refresh. SwiftUI cancels the pull's own task as soon as the
    /// screen redraws, which syncing causes, so the sync runs in a separate one.
    /// Returns what went wrong, if anything.
    func refresh() async -> String? {
        await Task {
            // One may be running from before the change being looked for.
            while syncing { try? await Task.sleep(for: .milliseconds(100)) }
            await sync()
            return syncError
        }.value
    }

    func sync() async {
        guard let client, !syncing else { return }
        let run = generation
        syncing = true
        defer { if run == generation { syncing = false } }
        do {
            let remote = try await client.list(prefix: "threads/").filter { Self.isSafe($0.key) }
            guard run == generation else { return }
            // An empty answer is far likelier a wrong setting than a deleted library.
            guard !remote.isEmpty else { throw ReaderError("The bucket has no Re:OS library in it any more.") }

            var changed = index.remote != remote
            index.remote = remote
            for (key, etag) in index.local where remote[key]?.etag != etag && !(remote[key] != nil && Self.isText(key)) {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(key))
                index.local[key] = nil
                changed = true
            }
            let wanted = remote.keys.filter { Self.isText($0) && index.local[$0] != remote[$0]?.etag }.sorted()
            var failure: Error?
            await withTaskGroup(of: Error?.self) { group in
                var rest = wanted[...]
                for _ in 0..<8 { if let key = rest.popFirst() { group.addTask { await self.fetchForSync(key) } } }
                while let error = await group.next() {
                    if let error { failure = error }
                    if failure == nil, run == generation, let key = rest.popFirst() { group.addTask { await self.fetchForSync(key) } }
                }
            }
            guard run == generation else { return }
            saveIndex()
            if changed || !wanted.isEmpty {
                let (root, objects) = (root, index.remote)
                snapshot = await Task.detached { ReaderSnapshot.build(root: root, objects: objects) }.value
                revision += 1
            }
            if let failure { throw failure }
            lastSync = Date()
            defaults.set(lastSync, forKey: "reader.lastSync")
            syncError = nil
            if keepAllOffline { fetchEverything() }
        } catch {
            if run == generation { syncError = error.localizedDescription }
        }
    }

    private func fetchForSync(_ key: String) async -> Error? {
        do { _ = try await file(key); return nil } catch { return error }
    }

    private func fetchEverything() {
        bulk?.cancel()
        let keys = index.remote.keys.filter { Self.isMedia($0) && index.local[$0] != index.remote[$0]?.etag }.sorted()
        pendingFiles = keys.count
        guard !keys.isEmpty else { return }
        bulk = Task {
            for key in keys {
                if Task.isCancelled { return }
                _ = try? await file(key)
                if Task.isCancelled { return }
                pendingFiles -= 1
            }
            saveIndex()
            // Files that failed stay counted, so the screen doesn't claim they're here.
            pendingFiles = keys.filter { index.local[$0] == nil }.count
            bulk = nil
        }
    }

    // MARK: Files

    func has(_ key: String) -> Bool { index.remote[key] != nil }

    /// A library file on this iPad, downloaded first if needed.
    func file(_ key: String) async throws -> URL {
        guard let object = index.remote[key], let client else { throw ReaderError("This file isn't in the library.") }
        let target = root.appendingPathComponent(key)
        if index.local[key] == object.etag, FileManager.default.fileExists(atPath: target.path) { return target }
        if let running = downloads[key] { return try await running.value }
        let run = generation
        let task = Task { () throws -> URL in
            let temp = try await client.download(key)
            guard run == self.generation, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: temp)
                throw CancellationError()
            }
            let fm = FileManager.default
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) { _ = try fm.replaceItemAt(target, withItemAt: temp) } else { try fm.moveItem(at: temp, to: target) }
            self.index.local[key] = object.etag
            if Self.isMedia(key), self.bulk == nil { self.saveIndex() }
            return target
        }
        downloads[key] = task
        defer { if run == generation { downloads[key] = nil } }
        return try await task.value
    }

    func text(_ key: String) -> String? {
        guard has(key) else { return nil }
        return try? String(contentsOf: root.appendingPathComponent(key), encoding: .utf8)
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(index) { try? data.write(to: indexFile, options: .atomic) }
    }

    // MARK: Reading

    func paper(_ ref: String) -> ReaderPaper? { snapshot.papers.first { $0.id == ref || $0.appId == ref } }
    func thread(_ id: String) -> ReaderThread? { snapshot.threads.first { $0.id == id } }
    func threadTitle(_ id: String) -> String { id == inboxSlug ? "Inbox" : thread(id)?.title ?? id }
    func subThreads(of id: String) -> [ReaderThread] { snapshot.threads.filter { $0.parentId == id && $0.status != "archived" } }

    /// Recently added first, the Mac app's default order.
    func papers(in thread: String) -> [ReaderPaper] { snapshot.papers.filter { $0.threadSlug == thread } }

    func notes(in folder: String) -> [ReaderNote] {
        let prefix = "\(folder)/notes/"
        return index.remote.compactMap { key, object -> ReaderNote? in
            guard key.hasPrefix(prefix), key.hasSuffix(".md") else { return nil }
            let name = String(key.dropFirst(prefix.count))
            guard !name.contains("/"), let raw = text(key) else { return nil }
            return NoteFile.parse(id: String(name.dropLast(3)), raw: raw, folder: "\(folder)/notes", fallbackDate: object.modified)
        }.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) }
    }

    func highlights(_ paper: ReaderPaper) -> [ReaderHighlight] {
        guard let raw = text("\(paper.folder)/highlights.json") else { return [] }
        struct Lossy: Decodable { let value: ReaderHighlight?; init(from d: Decoder) throws { value = try? ReaderHighlight(from: d) } }
        return ((try? JSONDecoder().decode([Lossy].self, from: Data(raw.utf8))) ?? []).compactMap(\.value)
    }
}

struct ReaderError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
