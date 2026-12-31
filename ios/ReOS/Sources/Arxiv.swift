import Foundation

/// Paper details fetched from a source, before it is saved to the library.
struct FetchedPaper: Sendable, Equatable {
    let arxivId: String
    let title: String
    let authors: [String]
    let abstract: String
    let publishedDate: String
    let categories: [String]
    let arxivUrl: String
}

enum ArxivError: LocalizedError {
    case notFound(String)
    case badPdf

    var errorDescription: String? {
        switch self {
        case .notFound(let id): return "Paper \(id) was not found on arXiv."
        case .badPdf: return "arXiv did not return a valid PDF."
        }
    }
}

/// arXiv lookup, ported from src/lib/arxiv.ts so both apps save identical
/// metadata: the export API first, the abstract page when it rate-limits.
enum Arxiv {
    private static let userAgent = "ReOS-iOS/0.1 (research paper manager)"

    /// The arXiv id in an id, arxiv.org or alphaxiv link (new-style ids only,
    /// like the desktop app).
    static func extractId(_ raw: String) -> String? {
        firstMatch(raw.trimmingCharacters(in: .whitespacesAndNewlines), #"(\d{4}\.\d{4,5})(v\d+)?"#, group: 1)
    }

    static func fetch(_ arxivId: String) async throws -> FetchedPaper {
        if let paper = try? await fromApi(arxivId) { return paper }
        if let paper = try? await fromHtml(arxivId) { return paper }
        throw ArxivError.notFound(arxivId)
    }

    static func downloadPdf(_ arxivId: String) async throws -> Data {
        let data = try await get("https://arxiv.org/pdf/\(arxivId).pdf")
        guard data.count >= 1024, data.prefix(5) == Data("%PDF-".utf8) else { throw ArxivError.badPdf }
        return data
    }

    // MARK: Sources

    private static func fromApi(_ id: String) async throws -> FetchedPaper? {
        let xml = String(decoding: try await get("https://export.arxiv.org/api/query?id_list=\(id)"), as: UTF8.self)
        if xml.contains("Rate exceeded") { return nil }
        guard let entry = firstMatch(xml, #"<entry>([\s\S]*?)</entry>"#, group: 1) else { return nil }
        let title = collapse(textOf(entry, "title") ?? "")
        if title.isEmpty || title.lowercased().contains("error") { return nil }
        return FetchedPaper(
            arxivId: id,
            title: title,
            authors: allMatches(entry, #"<author>[\s\S]*?<name>([\s\S]*?)</name>"#)
                .map { decodeEntities($0.trimmingCharacters(in: .whitespacesAndNewlines)) },
            abstract: collapse(textOf(entry, "summary") ?? ""),
            publishedDate: String((textOf(entry, "published") ?? "").prefix(10)),
            categories: allMatches(entry, #"<category\s+term="([^"]+)""#),
            arxivUrl: "https://arxiv.org/abs/\(id)")
    }

    private static func fromHtml(_ id: String) async throws -> FetchedPaper? {
        let html = String(decoding: try await get("https://arxiv.org/abs/\(id)"), as: UTF8.self)
        guard let title = meta(html, "citation_title") else { return nil }
        let authors = allMatches(html, #"<meta\s+name="citation_author"\s+content="([^"]+)""#).map { name -> String in
            let parts = name.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            return decodeEntities(parts.count > 1 ? "\(parts[1]) \(parts[0])" : parts[0])
        }
        let subjects = firstMatch(html, #"Subjects:[\s\S]*?</td>"#) ?? ""
        return FetchedPaper(
            arxivId: id,
            title: title,
            authors: authors,
            abstract: meta(html, "citation_abstract") ?? "",
            publishedDate: (meta(html, "citation_date") ?? "").replacingOccurrences(of: "/", with: "-"),
            categories: allMatches(subjects, #"\(([a-z-]+\.[A-Z]+)\)"#),
            arxivUrl: "https://arxiv.org/abs/\(id)")
    }

    private static func get(_ url: String) async throws -> Data {
        var req = URLRequest(url: URL(string: url)!)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    // MARK: Text helpers

    private static func textOf(_ body: String, _ tag: String) -> String? {
        firstMatch(body, "<\(tag)[^>]*>([\\s\\S]*?)</\(tag)>", group: 1).map(decodeEntities)
    }

    private static func meta(_ html: String, _ name: String) -> String? {
        firstMatch(html, "<meta\\s+name=\"\(name)\"\\s+content=\"([^\"]*)\"", group: 1)
            .map { collapse(decodeEntities($0)) }
    }

    private static func collapse(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func firstMatch(_ text: String, _ pattern: String, group: Int = 0) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: group), in: text) else { return nil }
        return String(text[r])
    }

    private static func allMatches(_ text: String, _ pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            Range(m.range(at: 1), in: text).map { String(text[$0]) }
        }
    }
}
