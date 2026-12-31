import Foundation

/// A paper as shown on the iPad: meta.json plus what sits next to it.
struct ReaderPaper: Identifiable, Hashable, Sendable {
    /// Folder name on disk (arXiv id, `local-…` or `web-…`).
    let id: String
    let appId: String
    let threadSlug: String
    let title: String
    let authors: [String]
    let abstract: String
    let published: String
    let categories: [String]
    let status: String
    let rating: Int
    let arxivUrl: String
    let sourceUrl: String
    let links: [String]
    let addedAt: String
    let contextNote: String
    let queuedAt: String?
    let dueDate: String?
    let hasPdf: Bool
    let hasSummary: Bool

    var folder: String { "threads/\(threadSlug)/papers/\(id)" }
    var pdfKey: String { "\(folder)/paper.pdf" }
    var byline: String { authors.prefix(3).joined(separator: ", ") + (authors.count > 3 ? " et al." : "") }

    func matches(_ query: String) -> Bool {
        let terms = query.lowercased().split(separator: " ")
        guard !terms.isEmpty else { return true }
        let text = "\(title) \(authors.joined(separator: " ")) \(id)".lowercased()
        return terms.allSatisfy { text.contains($0) }
    }
}

struct ReaderThread: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let question: String
    let status: String
    let createdAt: String
    let parentId: String?
}

struct ReaderNote: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let updated: String
    let body: String
    /// Folder that relative media paths start from.
    let folder: String
}

struct ReaderHighlight: Decodable, Sendable {
    struct Area: Decodable, Sendable { let page: Int; let x, y, width, height: Double }
    let areas: [Area]
}

/// Everything the lists need, built from the downloaded files.
struct ReaderSnapshot: Sendable {
    var papers: [ReaderPaper] = []
    var threads: [ReaderThread] = []

    static func build(root: URL, objects: [String: S3Object]) -> ReaderSnapshot {
        struct Meta: Decodable {
            let id, arxivId, title, abstract, publishedDate, readingStatus, arxivUrl, sourceUrl, addedAt, contextNote, queuedAt, dueDate: String?
            let authors, categories, links: [String]?
            let rating: Double?

            enum Keys: String, CodingKey {
                case id, arxivId, title, abstract, publishedDate, readingStatus, arxivUrl, sourceUrl, addedAt, contextNote, queuedAt, dueDate
                case authors, categories, links, rating
            }

            // One odd field must not hide the whole paper.
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Keys.self)
                func text(_ k: Keys) -> String? { try? c.decode(String.self, forKey: k) }
                func list(_ k: Keys) -> [String]? { try? c.decode([String].self, forKey: k) }
                id = text(.id); arxivId = text(.arxivId); title = text(.title); abstract = text(.abstract)
                publishedDate = text(.publishedDate); readingStatus = text(.readingStatus); arxivUrl = text(.arxivUrl)
                sourceUrl = text(.sourceUrl); addedAt = text(.addedAt); contextNote = text(.contextNote)
                queuedAt = text(.queuedAt); dueDate = text(.dueDate)
                authors = list(.authors); categories = list(.categories); links = list(.links)
                rating = try? c.decode(Double.self, forKey: .rating)
            }
        }

        var out = ReaderSnapshot()
        let decoder = JSONDecoder()
        for key in objects.keys where key.hasSuffix("/meta.json") {
            let parts = key.components(separatedBy: "/")
            guard let data = try? Data(contentsOf: root.appendingPathComponent(key)) else { continue }
            if parts.count == 3, parts[0] == "threads", let m = try? decoder.decode(StoredThread.self, from: data) {
                out.threads.append(ReaderThread(id: parts[1], title: m.title, question: m.question, status: m.status,
                                                createdAt: m.createdAt, parentId: m.parentId))
            } else if parts.count == 5, parts[0] == "threads", parts[2] == "papers",
                      let m = try? decoder.decode(Meta.self, from: data) {
                let folder = parts.dropLast().joined(separator: "/")
                out.papers.append(ReaderPaper(
                    id: parts[3], appId: m.id ?? parts[3], threadSlug: parts[1], title: PlainMath.clean(m.title ?? parts[3]),
                    authors: m.authors ?? [], abstract: PlainMath.clean(m.abstract ?? ""), published: String((m.publishedDate ?? "").prefix(10)),
                    categories: m.categories ?? [], status: m.readingStatus ?? "unread", rating: min(5, max(0, Int(m.rating ?? 0))),
                    arxivUrl: m.arxivUrl ?? "", sourceUrl: m.sourceUrl ?? "", links: m.links ?? [], addedAt: m.addedAt ?? "",
                    contextNote: m.contextNote ?? "", queuedAt: m.queuedAt, dueDate: m.dueDate,
                    hasPdf: objects["\(folder)/paper.pdf"] != nil, hasSummary: objects["\(folder)/summary.md"] != nil))
            }
        }
        out.papers.sort { ($0.addedAt, $0.id) > ($1.addedAt, $1.id) }
        out.threads.sort { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
        return out
    }
}

/// Reads a note file (same frontmatter rules as src/lib/note-format.ts).
enum NoteFile {
    static func parse(id: String, raw: String, folder: String, fallbackDate: String) -> ReaderNote {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        var fields: [String: String] = [:]
        var body = text
        if text.hasPrefix("---\n"), let end = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) {
            for line in text[..<end.lowerBound].split(separator: "\n").dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\""), let s = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) { value = s }
                fields[line[..<colon].trimmingCharacters(in: .whitespaces)] = value
            }
            body = String(text[end.upperBound...].drop { $0 == "\n" })
        }
        let heading = body.split(separator: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
        let title = [fields["title"], heading, id].compactMap { $0 }.first { !$0.isEmpty } ?? id
        let updated = [fields["updatedAt"], fields["createdAt"], fallbackDate].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        return ReaderNote(id: id, title: title, updated: updated, body: body, folder: folder)
    }
}

/// Titles can hold short inline TeX (`$\pi_0$`). Lists are plain text, so show
/// the closest Unicode instead of raw TeX.
enum PlainMath {
    private static let symbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε", "theta": "θ", "lambda": "λ",
        "mu": "μ", "nu": "ν", "pi": "π", "rho": "ρ", "sigma": "σ", "tau": "τ", "phi": "φ", "varphi": "φ", "psi": "ψ", "omega": "ω",
        "Delta": "Δ", "Gamma": "Γ", "Lambda": "Λ", "Omega": "Ω", "Phi": "Φ", "Psi": "Ψ", "Sigma": "Σ", "Theta": "Θ",
        "times": "×", "infty": "∞", "to": "→", "rightarrow": "→", "leq": "≤", "geq": "≥", "approx": "≈", "sim": "~", "ell": "ℓ", "cdot": "·"
    ]
    private static let subs: [Character: Character] = ["0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉"]
    private static let sups: [Character: Character] = ["0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹"]
    private static let span = try! NSRegularExpression(pattern: #"(?<!\\)\$([^$\n]+?)\$"#)

    static func clean(_ text: String) -> String {
        guard text.contains("$") else { return text }
        var out = text
        for m in span.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let whole = Range(m.range, in: text), let inner = Range(m.range(at: 1), in: text) else { continue }
            out.replaceSubrange(whole, with: convert(String(text[inner])))
        }
        return out
    }

    private static func convert(_ tex: String) -> String {
        var out = "", chars = Array(tex)[...]
        var shift: [Character: Character]?
        var depth = 0, shiftDepth = 0
        while let c = chars.popFirst() {
            if c == "\\" {
                var name = ""
                while let n = chars.first, n.isLetter { name.append(n); chars.removeFirst() }
                if name.isEmpty, let n = chars.popFirst() { out.append(n) } else { out += symbols[name] ?? "" }
                if depth == shiftDepth { shift = nil }
            } else if c == "_" || c == "^" {
                shift = c == "_" ? subs : sups
                shiftDepth = depth
            } else if c == "{" { depth += 1
            } else if c == "}" {
                depth -= 1
                if depth <= shiftDepth { shift = nil }
            } else {
                out.append(shift?[c] ?? c)
                if depth == shiftDepth { shift = nil }
            }
        }
        return out
    }
}

/// Due dates are local calendar days, as in src/lib/queue.ts.
enum Due {
    private static func day(_ s: String) -> Date? {
        let p = s.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))
    }

    static func daysLeft(_ s: String?) -> Int? {
        guard let s, let d = day(s) else { return nil }
        return Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: Date()), to: d).day
    }

    static func label(_ s: String?) -> String {
        guard let s, let n = daysLeft(s), let d = day(s) else { return "" }
        switch n {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        case ..<0: return "\(-n)d overdue"
        case ..<7: return d.formatted(.dateTime.weekday(.abbreviated))
        default: return d.formatted(.dateTime.month(.abbreviated).day())
        }
    }

    static func group(_ s: String?) -> Int {
        guard let n = daysLeft(s) else { return 5 }
        return n < 0 ? 0 : n == 0 ? 1 : n == 1 ? 2 : n <= 7 ? 3 : 4
    }
    static let groups = ["Overdue", "Today", "Tomorrow", "Next 7 days", "Later", "No due date"]
}
