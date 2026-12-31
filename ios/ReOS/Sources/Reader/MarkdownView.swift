import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct MarkdownDocument: Equatable {
    enum Kind: String { case summary, note }
    let kind: Kind
    let markdown: String
    /// Library folder that relative media paths start from.
    let base: String
    var title = ""
    var date = ""
}

/// Shows a summary or a note with the Mac app's markdown and math rendering
/// (ios/web, bundled into Web/).
struct MarkdownView: UIViewRepresentable {
    @EnvironmentObject private var store: ReaderStore
    @EnvironmentObject private var nav: ReaderNav
    @Environment(\.theme) private var theme
    @AppStorage("reader.textSize") private var size = 17
    let document: MarkdownDocument

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(LibraryScheme(store: store), forURLScheme: "reos")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: URL(string: "reos://app/index.html")!))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        let c = context.coordinator
        c.open = { ref in if let paper = store.paper(ref) { nav.open(.paper(paper.id)) } }
        c.look = (theme.rawValue, size)
        c.document = document
        c.papers = store.snapshot.papers.flatMap { [$0.id, $0.appId] }
        c.apply(web)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var document: MarkdownDocument?
        var papers: [String] = []
        var look = ("dracula", 17)
        var open: (String) -> Void = { _ in }
        private var ready = false
        private var shown: MarkdownDocument?
        private var shownLook: (String, Int)?

        func apply(_ web: WKWebView) {
            guard ready, let document else { return }
            if shownLook == nil || shownLook! != look {
                shownLook = look
                web.callAsyncJavaScript("reos.style(theme, size)", arguments: ["theme": look.0, "size": look.1], in: nil, in: .page)
            }
            if shown != document {
                shown = document
                let payload: [String: Any] = ["kind": document.kind.rawValue, "markdown": document.markdown, "base": document.base,
                                              "title": document.title, "date": document.date, "papers": papers]
                web.callAsyncJavaScript("reos.render(payload)", arguments: ["payload": payload], in: nil, in: .page)
            }
        }

        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) { ready = true; apply(web) }

        func webViewWebContentProcessDidTerminate(_ web: WKWebView) {
            ready = false; shown = nil; shownLook = nil
            web.load(URLRequest(url: URL(string: "reos://app/index.html")!))
        }

        // Only our own page loads here. Paper links open in the app, web links in Safari when tapped.
        func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if url.scheme == "reos", url.path == "/index.html" { return .allow }
            guard action.navigationType == .linkActivated else { return .cancel }
            if url.scheme == "paper" {
                let ref = url.absoluteString.dropFirst("paper:".count)
                open(ref.removingPercentEncoding ?? String(ref))
            } else if ["https", "http", "mailto"].contains(url.scheme ?? "") {
                await UIApplication.shared.open(url)
            }
            return .cancel
        }
    }
}

/// Serves reos://app/… : the bundled renderer, and library media under /lib/.
@MainActor
private final class LibraryScheme: NSObject, WKURLSchemeHandler {
    private let store: ReaderStore
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]
    init(store: ReaderStore) { self.store = store }

    func webView(_ web: WKWebView, start task: WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        running[id] = Task {
            do {
                guard let url = task.request.url else { throw URLError(.badURL) }
                let file: URL
                if url.path.hasPrefix("/lib/") {
                    let key = String(url.path.dropFirst(5))
                    // Pictures and video only: never a page that could run here.
                    guard let type = UTType(filenameExtension: (key as NSString).pathExtension),
                          type.conforms(to: .image) || type.conforms(to: .audiovisualContent) else { throw URLError(.noPermissionsToReadFile) }
                    file = try await store.file(key)
                } else {
                    guard !url.path.contains(".."), let bundled = Bundle.main.url(forResource: "Web", withExtension: nil) else { throw URLError(.fileDoesNotExist) }
                    file = bundled.appendingPathComponent(url.path)
                }
                let data = try await Task.detached { try Data(contentsOf: file) }.value
                guard !Task.isCancelled else { return }
                let mime = ["js": "text/javascript", "css": "text/css", "html": "text/html"][file.pathExtension]
                    ?? UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": mime, "Content-Length": String(data.count), "Access-Control-Allow-Origin": "*"])!)
                task.didReceive(data)
                task.didFinish()
            } catch {
                if !Task.isCancelled { task.didFailWithError(error) }
            }
            running[id] = nil
        }
    }

    // WebKit throws if a stopped task is answered; the task checks isCancelled.
    func webView(_ web: WKWebView, stop task: WKURLSchemeTask) { running.removeValue(forKey: ObjectIdentifier(task))?.cancel() }
}
