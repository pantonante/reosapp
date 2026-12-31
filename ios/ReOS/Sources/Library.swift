import Foundation

// The Re:OS library in Google Drive, written exactly like the MCP server
// (mcp/src/mutate.ts) writes it on the Mac:
//
//   <library>/threads/<slug>/meta.json
//   <library>/threads/<slug>/papers/<arxivId>/{meta.json, paper.pdf}
//   <library>/_reos/external-changes.json   ← bumped after every write
//
// The Mac app watches that stamp (and re-checks every meta.json on focus),
// so whatever the phone adds shows up there once Google Drive syncs it.

let inboxSlug = "inbox"

/// threads/<slug>/meta.json
struct StoredThread: Codable, Hashable, Sendable {
    var id: String
    var title: String
    var question: String
    var status: String
    var createdAt: String
    var updatedAt: String
    var parentId: String?

    enum CodingKeys: String, CodingKey { case id, title, question, status, createdAt, updatedAt, parentId }

    init(id: String, title: String, question: String, status: String,
         createdAt: String, updatedAt: String, parentId: String?) {
        self.id = id; self.title = title; self.question = question; self.status = status
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.parentId = parentId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decode(String.self, forKey: .title)) ?? id
        question = (try? c.decode(String.self, forKey: .question)) ?? ""
        status = (try? c.decode(String.self, forKey: .status)) ?? "active"
        createdAt = (try? c.decode(String.self, forKey: .createdAt)) ?? ""
        updatedAt = (try? c.decode(String.self, forKey: .updatedAt)) ?? createdAt
        parentId = try? c.decodeIfPresent(String.self, forKey: .parentId)
    }

    // parentId is written as null, not left out, matching the other writers.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(question, forKey: .question)
        try c.encode(status, forKey: .status)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(parentId, forKey: .parentId)
    }
}

/// threads/<slug>/papers/<arxivId>/meta.json — the fields the MCP server writes.
struct StoredPaper: Encodable {
    var id: String
    var arxivId: String
    var title: String
    var authors: [String]
    var abstract: String
    var publishedDate: String
    var categories: [String]
    var tags: [String]
    var readingStatus: String
    var rating: Int?
    var arxivUrl: String
    var addedAt: String
    var links: [String]
    var orderInThread: Int?
    var contextNote: String?

    enum CodingKeys: String, CodingKey {
        case id, arxivId, title, authors, abstract, publishedDate, categories, tags
        case readingStatus, rating, arxivUrl, addedAt, links, orderInThread, contextNote
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(arxivId, forKey: .arxivId)
        try c.encode(title, forKey: .title)
        try c.encode(authors, forKey: .authors)
        try c.encode(abstract, forKey: .abstract)
        try c.encode(publishedDate, forKey: .publishedDate)
        try c.encode(categories, forKey: .categories)
        try c.encode(tags, forKey: .tags)
        try c.encode(readingStatus, forKey: .readingStatus)
        try c.encode(rating, forKey: .rating) // explicit null
        try c.encode(arxivUrl, forKey: .arxivUrl)
        try c.encode(addedAt, forKey: .addedAt)
        try c.encode(links, forKey: .links)
        try c.encodeIfPresent(orderInThread, forKey: .orderInThread)
        try c.encodeIfPresent(contextNote, forKey: .contextNote)
    }
}

/// A thread as listed in the app.
struct ThreadItem: Identifiable, Hashable, Sendable {
    let slug: String
    let folderId: String
    let meta: StoredThread
    var id: String { slug }
    var isInbox: Bool { slug == inboxSlug }
}

/// Where an arXiv id already lives in the library.
struct ExistingPaper: Sendable, Equatable {
    let threadSlug: String
}

enum LibraryError: LocalizedError {
    case notALibrary
    case alreadyExists(String)

    var errorDescription: String? {
        switch self {
        case .notALibrary: return "That folder has no threads/ folder. Pick the folder Re:OS uses on your Mac."
        case .alreadyExists(let slug): return "This paper is already in the library (\(slug == inboxSlug ? "Inbox" : "a thread"))."
        }
    }
}

@MainActor
final class Library: ObservableObject {
    let drive: DriveClient
    let rootId: String
    let rootName: String

    @Published private(set) var threads: [ThreadItem] = []
    @Published private(set) var loadingThreads = false
    @Published var threadsError: String?

    private var threadsFolderId: String?

    init(drive: DriveClient, rootId: String, rootName: String) {
        self.drive = drive
        self.rootId = rootId
        self.rootName = rootName
    }

    // MARK: Reading

    func refreshThreads() async {
        loadingThreads = true
        defer { loadingThreads = false }
        do {
            let folders = try await drive.children(of: try await threadsFolder(), foldersOnly: true)
            let metas = try await readMetaFiles(in: folders.map(\.id))
            var items: [ThreadItem] = []
            for folder in folders {
                guard let data = metas[folder.id],
                      let meta = try? JSONDecoder().decode(StoredThread.self, from: data) else { continue }
                items.append(ThreadItem(slug: folder.name, folderId: folder.id, meta: meta))
            }
            threads = items
                .filter { $0.meta.status != "archived" }
                .sorted { a, b in
                    if a.isInbox != b.isInbox { return a.isInbox }
                    return a.meta.updatedAt > b.meta.updatedAt
                }
            threadsError = nil
        } catch {
            threadsError = error.localizedDescription
        }
    }

    /// The thread that already holds this arXiv id, if any.
    func findExisting(_ arxivId: String) async throws -> ExistingPaper? {
        let threadsId = try await threadsFolder()
        let q = "name = \(DriveClient.quote(arxivId)) and mimeType = \(DriveClient.quote(DriveClient.folderMime)) and trashed = false"
        for candidate in try await drive.list(q) {
            // <threads>/<slug>/papers/<arxivId>: check it's inside this library.
            guard let papersId = candidate.parents?.first else { continue }
            let papers = try await drive.get(papersId)
            guard papers.name == "papers", let threadId = papers.parents?.first else { continue }
            let thread = try await drive.get(threadId)
            if thread.parents?.contains(threadsId) == true { return ExistingPaper(threadSlug: thread.name) }
        }
        return nil
    }

    // MARK: Writing

    func createThread(title: String, question: String) async throws -> ThreadItem {
        let threadsId = try await threadsFolder()
        let existing = Set(try await drive.children(of: threadsId, foldersOnly: true).map(\.name))
        var slug = Self.freshId("t")
        while existing.contains(slug) { slug = Self.freshId("t") }
        let now = Self.timestamp()
        let meta = StoredThread(id: slug, title: title, question: question, status: "active",
                                createdAt: now, updatedAt: now, parentId: nil)
        let folder = try await drive.createFolder(named: slug, in: threadsId)
        _ = try await drive.createFolder(named: "papers", in: folder.id)
        _ = try await drive.upload(name: "meta.json", in: folder.id, data: try Self.json(meta), mimeType: "application/json")
        try await touchExternalChanges()
        let item = ThreadItem(slug: slug, folderId: folder.id, meta: meta)
        threads.insert(item, at: threads.first?.isInbox == true ? 1 : 0)
        return item
    }

    /// Save a paper into a thread: PDF first, then meta.json (so a failed
    /// import never leaves a folder the Mac would pick up), then the stamp.
    func addPaper(_ paper: FetchedPaper, pdf: Data?, to threadSlug: String, contextNote: String?,
                  progress: @escaping (String) -> Void) async throws {
        progress("Checking the library…")
        if let existing = try await findExisting(paper.arxivId) {
            throw LibraryError.alreadyExists(existing.threadSlug)
        }
        let threadFolder = try await threadFolderId(threadSlug)
        let papersFolder = try await drive.ensureFolder(named: "papers", in: threadFolder)
        let order = threadSlug == inboxSlug ? nil : try await nextOrder(papersFolder.id)
        let note = contextNote?.trimmingCharacters(in: .whitespacesAndNewlines)
        let meta = StoredPaper(
            id: Self.freshId("p"), arxivId: paper.arxivId, title: paper.title, authors: paper.authors,
            abstract: paper.abstract, publishedDate: paper.publishedDate, categories: paper.categories,
            tags: [], readingStatus: "unread", rating: nil, arxivUrl: paper.arxivUrl,
            addedAt: Self.timestamp(), links: [], orderInThread: order,
            contextNote: (note?.isEmpty ?? true) ? nil : note)

        let folder = try await drive.createFolder(named: paper.arxivId, in: papersFolder.id)
        do {
            if let pdf {
                progress("Uploading PDF…")
                _ = try await drive.upload(name: "paper.pdf", in: folder.id, data: pdf, mimeType: "application/pdf")
            }
            progress("Saving…")
            _ = try await drive.upload(name: "meta.json", in: folder.id, data: try Self.json(meta), mimeType: "application/json")
        } catch {
            try? await drive.trash(folder.id)
            throw error
        }
        try await touchExternalChanges()
    }

    // MARK: Helpers

    private func threadsFolder() async throws -> String {
        if let threadsFolderId { return threadsFolderId }
        guard let folder = try await drive.child(named: "threads", in: rootId), folder.isFolder else {
            throw LibraryError.notALibrary
        }
        threadsFolderId = folder.id
        return folder.id
    }

    private func threadFolderId(_ slug: String) async throws -> String {
        if let known = threads.first(where: { $0.slug == slug }) { return known.folderId }
        let threadsId = try await threadsFolder()
        if let folder = try await drive.child(named: slug, in: threadsId) { return folder.id }
        guard slug == inboxSlug else { throw LibraryError.notALibrary }
        // Mirror of ensureInbox for a library the Mac app never opened.
        let folder = try await drive.createFolder(named: inboxSlug, in: threadsId)
        let now = Self.timestamp()
        let meta = StoredThread(id: inboxSlug, title: "Inbox", question: "", status: "active",
                                createdAt: now, updatedAt: now, parentId: nil)
        _ = try await drive.createFolder(named: "papers", in: folder.id)
        _ = try await drive.upload(name: "meta.json", in: folder.id, data: try Self.json(meta), mimeType: "application/json")
        return folder.id
    }

    /// One past the highest orderInThread in the thread (or the paper count),
    /// like nextOrder in mcp/src/mutate.ts.
    private func nextOrder(_ papersFolderId: String) async throws -> Int {
        let paperFolders = try await drive.children(of: papersFolderId, foldersOnly: true)
        var maxOrder = paperFolders.count - 1
        struct Order: Decodable { let orderInThread: Int? }
        for data in try await readMetaFiles(in: paperFolders.map(\.id)).values {
            if let order = try? JSONDecoder().decode(Order.self, from: data).orderInThread, order > maxOrder {
                maxOrder = order
            }
        }
        return maxOrder + 1
    }

    /// meta.json contents for each of these folders, keyed by folder id.
    private func readMetaFiles(in folderIds: [String]) async throws -> [String: Data] {
        var files: [DriveFile] = []
        // Batch the lookups: one query per 25 folders.
        for start in stride(from: 0, to: folderIds.count, by: 25) {
            let batch = folderIds[start..<min(start + 25, folderIds.count)]
            let parents = batch.map { "\(DriveClient.quote($0)) in parents" }.joined(separator: " or ")
            files += try await drive.list("name = 'meta.json' and trashed = false and (\(parents))")
        }
        let drive = self.drive
        var out: [String: Data] = [:]
        // Download a few at a time.
        for start in stride(from: 0, to: files.count, by: 8) {
            let batch = Array(files[start..<min(start + 8, files.count)])
            try await withThrowingTaskGroup(of: (String, Data)?.self) { group in
                for file in batch {
                    group.addTask {
                        guard let parent = file.parents?.first else { return nil }
                        return (parent, try await drive.download(file.id))
                    }
                }
                for try await result in group { if let (parent, data) = result { out[parent] = data } }
            }
        }
        return out
    }

    /// Bump the stamp the Mac app watches (same file the MCP server writes).
    private func touchExternalChanges() async throws {
        let meta = try await drive.ensureFolder(named: "_reos", in: rootId)
        let body = try Self.json(["updatedAt": Self.timestamp(), "source": "reos-ios"])
        if let file = try await drive.child(named: "external-changes.json", in: meta.id) {
            try await drive.update(file.id, data: body, mimeType: "application/json")
        } else {
            _ = try await drive.upload(name: "external-changes.json", in: meta.id, data: body, mimeType: "application/json")
        }
    }

    private static var lastStamp: Int64 = 0

    /// Timestamp ids (`t…`/`p…`) like the other writers, strictly increasing.
    static func freshId(_ prefix: String) -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        lastStamp = max(now, lastStamp + 1)
        return "\(prefix)\(lastStamp)"
    }

    /// ISO 8601 with milliseconds in UTC, the same text as JS toISOString(),
    /// so the Mac can compare stamps as strings.
    static func timestamp(_ date: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }

    static func json<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
