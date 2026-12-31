import SwiftUI

struct PaperScreen: View {
    @EnvironmentObject private var store: ReaderStore
    @EnvironmentObject private var nav: ReaderNav
    @Environment(\.theme) private var theme
    @AppStorage("reader.details") private var details = true
    @State private var portraitDetails = false
    @StateObject private var pdf: PDFController
    let paper: ReaderPaper

    init(paper: ReaderPaper) {
        self.paper = paper
        _pdf = StateObject(wrappedValue: PDFController(paperId: paper.id))
    }

    var body: some View {
        GeometryReader { geo in
            // Beside the page when there's room, over it otherwise.
            let wide = geo.size.width > 900
            let shown = !nav.fullScreen && (wide ? details : portraitDetails)
            VStack(spacing: 0) {
                if !nav.fullScreen {
                    HStack {
                        Segments(options: [(.pdf, "PDF", "doc.text"), (.summary, "Summary", "book"), (.notes, "Notes", "text.book.closed")], selection: $nav.mode)
                        Spacer()
                        IconButton(icon: "sidebar.right", label: "Paper details", look: shown ? .on : .plain) { if wide { details.toggle() } else { portraitDetails.toggle() } }
                    }
                    .padding(.horizontal, 8).frame(height: 56)
                    theme.border.opacity(0.7).frame(height: 1)
                }
                HStack(spacing: 0) {
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if shown && wide { panel }
                }
                .overlay(alignment: .trailing) { if shown && !wide { panel.shadow(color: .black.opacity(0.35), radius: 24, x: -8) } }
            }
        }
        .onChange(of: nav.mode) { nav.fullScreen = false }
    }

    private var panel: some View {
        HStack(spacing: 0) { theme.border.opacity(0.7).frame(width: 1); PaperDetails(paper: paper) }.frame(width: 308).background(theme.card)
    }

    @ViewBuilder private var content: some View {
        switch nav.mode {
        case .pdf: PDFPane(paper: paper, pdf: pdf)
        case .summary: SummaryPane(paper: paper)
        case .notes: NotesPane(folder: paper.folder, empty: "No notes on this paper.\nNotes you write on your Mac appear here.")
        }
    }
}

private struct PDFPane: View {
    @EnvironmentObject private var store: ReaderStore
    @EnvironmentObject private var nav: ReaderNav
    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL
    let paper: ReaderPaper
    @ObservedObject var pdf: PDFController
    @State private var state = Load.loading
    enum Load: Equatable { case loading, ready, failed(String) }

    var body: some View {
        if !paper.hasPdf {
            VStack(spacing: 14) {
                Text(paper.sourceUrl.isEmpty ? "This paper has no PDF." : "This paper is a web page.").foregroundStyle(theme.mutedFg)
                if let url = URL(string: paper.sourceUrl), url.scheme?.hasPrefix("http") == true { Button("Open in Safari") { openURL(url) }.frame(minHeight: 44) }
            }
        } else {
            VStack(spacing: 0) {
                toolbar
                theme.border.opacity(0.7).frame(height: 1)
                ZStack {
                    theme.muted.opacity(0.5)
                    switch state {
                    case .ready: PDFKitView(controller: pdf)
                    case .loading: ProgressView("Loading PDF…")
                    case .failed(let message):
                        VStack(spacing: 12) {
                            Text(message).foregroundStyle(theme.mutedFg).multilineTextAlignment(.center)
                            Button("Try again") { Task { await load() } }.frame(minHeight: 44)
                        }
                        .padding(40)
                    }
                }
                .overlay(alignment: .bottom) { if state == .ready { PenBar(pdf: pdf).padding(.bottom, 18) } }
                .overlay(alignment: .top) {
                    if let error = pdf.saveError {
                        Text(error).font(.system(size: 14)).foregroundStyle(theme.red).padding(12).panel().padding(12)
                    }
                }
            }
            .task { if state != .ready { await load() } }
        }
    }

    private func load() async {
        state = .loading
        do {
            let url = try await store.file(paper.pdfKey)
            state = pdf.open(url, highlights: store.highlights(paper)) ? .ready : .failed("This PDF can't be opened.")
        } catch is CancellationError {
        } catch { state = .failed("Couldn't download this PDF.\n\(error.localizedDescription)") }
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            IconButton(icon: "chevron.left", label: "Previous page") { pdf.turn(-1) }.disabled(pdf.page <= 1).opacity(pdf.page <= 1 ? 0.35 : 1)
            Text("\(pdf.page) / \(pdf.pageCount == 0 ? "—" : String(pdf.pageCount))").accessibilityIdentifier("page")
            IconButton(icon: "chevron.right", label: "Next page") { pdf.turn(1) }.disabled(pdf.page >= pdf.pageCount).opacity(pdf.page >= pdf.pageCount ? 0.35 : 1)
            Spacer()
            IconButton(icon: "minus", label: "Zoom out") { pdf.zoom(by: 1 / 1.2) }
            Text("\(Int((pdf.zoom * 100).rounded()))%").frame(minWidth: 44)
            IconButton(icon: "plus", label: "Zoom in") { pdf.zoom(by: 1.2) }
            IconButton(icon: "circle.lefthalf.filled", label: "Invert page colors", look: pdf.inverted ? .on : .plain) { pdf.inverted.toggle() }
            IconButton(icon: nav.fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", label: "Full screen", look: nav.fullScreen ? .on : .plain) { nav.fullScreen.toggle() }
        }
        .font(.system(size: 13, design: .monospaced)).foregroundStyle(theme.mutedFg)
        .padding(.horizontal, 8).frame(height: 48)
    }
}

/// Pen and eraser; colors and sizes appear while one is in use. Tapping the
/// tool in use puts it away.
private struct PenBar: View {
    @Environment(\.theme) private var theme
    @ObservedObject var pdf: PDFController

    var body: some View {
        HStack(spacing: 2) {
            IconButton(icon: "pencil.tip", label: "Pen", look: pdf.tool == .pen ? .on : .plain) { pick(.pen) }
            IconButton(icon: "eraser", label: "Eraser", look: pdf.tool == .eraser ? .on : .plain) { pick(.eraser) }
            if pdf.tool != nil { options }
        }
        .padding(6)
        .panel()
        .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
        .animation(.easeOut(duration: 0.15), value: pdf.tool == nil)
    }

    private func pick(_ tool: PDFController.Tool) { pdf.tool = pdf.tool == tool ? nil : tool }

    private var options: some View {
        HStack(spacing: 2) {
            theme.border.frame(width: 1, height: 28).padding(.horizontal, 8)
            ForEach(PenColor.allCases) { c in
                swatch(c.rawValue.capitalized, on: pdf.color == c) { pdf.color = c } content: {
                    Circle().fill(Color(uiColor: c.ui)).overlay(Circle().strokeBorder(Color.gray.opacity(0.7))).frame(width: 24, height: 24)
                }
            }
            theme.border.frame(width: 1, height: 28).padding(.horizontal, 8)
            ForEach(PenSize.allCases) { s in
                swatch(s.label, on: pdf.size == s) { pdf.size = s } content: { Circle().fill(theme.fg).frame(width: s.dot, height: s.dot) }
            }
        }
    }

    // While erasing, nothing is selected; any choice goes back to writing.
    private func swatch<C: View>(_ label: String, on: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> C) -> some View {
        let on = on && pdf.tool == .pen
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return Button(action: action) {
            content().frame(width: 44, height: 44).background(on ? theme.muted : .clear, in: shape)
                .overlay(shape.strokeBorder(on ? theme.accent : .clear)).contentShape(shape)
        }
        .buttonStyle(.plain).accessibilityLabel(label).accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct SummaryPane: View {
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme
    let paper: ReaderPaper

    var body: some View {
        if let text = store.text("\(paper.folder)/summary.md"), !text.isEmpty {
            VStack(spacing: 0) {
                HStack { SectionLabel("Summary"); Spacer(); TextSizeButtons() }.padding(.leading, 18).padding(.trailing, 8).frame(height: 48)
                theme.border.opacity(0.7).frame(height: 1)
                MarkdownView(document: MarkdownDocument(kind: .summary, markdown: text, base: paper.folder))
            }
        } else {
            VStack(spacing: 14) {
                Image(systemName: "book").font(.system(size: 26, weight: .light))
                Text("No summary yet.\nSummaries are written on your Mac and appear here after a sync.").multilineTextAlignment(.center)
            }
            .foregroundStyle(theme.mutedFg)
        }
    }
}

private struct TextSizeButtons: View {
    @Environment(\.theme) private var theme
    @AppStorage("reader.textSize") private var size = 17
    var body: some View {
        HStack(spacing: 0) {
            button("Smaller text", 14) { size = max(13, size - 1) }
            button("Larger text", 21) { size = min(26, size + 1) }
        }
    }
    private func button(_ label: String, _ points: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text("A").font(.system(size: points)).foregroundStyle(theme.mutedFg).frame(width: 44, height: 44).contentShape(Rectangle()) }
            .buttonStyle(.plain).accessibilityLabel(label)
    }
}

struct NotesPane: View {
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme
    let folder: String
    let empty: String
    @State private var selected: String?

    var body: some View {
        let notes = store.notes(in: folder)
        if let note = notes.first(where: { $0.id == selected }) ?? notes.first {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    SectionLabel("Notes · \(notes.count)").padding(.horizontal, 16).frame(height: 48)
                    ScrollView {
                        VStack(spacing: 3) {
                            ForEach(notes) { n in
                                Button { selected = n.id } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(n.title).font(.system(size: 14, weight: .medium)).lineLimit(2).multilineTextAlignment(.leading)
                                        Text(n.updated.prefix(10)).font(.system(size: 12, design: .monospaced)).foregroundStyle(theme.mutedFg)
                                    }
                                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(n.id == note.id ? theme.accent.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                }
                .frame(width: 210)
                theme.border.opacity(0.7).frame(width: 1)
                VStack(spacing: 0) {
                    HStack { Spacer(); TextSizeButtons() }.padding(.trailing, 8).frame(height: 48)
                    theme.border.opacity(0.7).frame(height: 1)
                    MarkdownView(document: MarkdownDocument(kind: .note, markdown: note.body, base: note.folder, title: note.title, date: String(note.updated.prefix(10))))
                        .id(note.id)
                }
            }
        } else {
            Text(empty).foregroundStyle(theme.mutedFg).multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct PaperDetails: View {
    @EnvironmentObject private var store: ReaderStore
    @EnvironmentObject private var nav: ReaderNav
    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL
    let paper: ReaderPaper

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(paper.title).font(.system(size: 16, weight: .semibold))
                    Text(paper.authors.joined(separator: ", ")).font(.system(size: 14)).foregroundStyle(theme.mutedFg)
                    HStack(spacing: 6) { ForEach(paper.categories.prefix(4), id: \.self) { Badge(text: $0) } }
                }
                section("Reading status") { HStack(spacing: 8) { StatusDot(status: paper.status); Text(paper.status.capitalized) } }
                if paper.queuedAt != nil { section("Queue") { Label(paper.dueDate == nil ? "No due date" : "Due \(Due.label(paper.dueDate))", systemImage: "calendar") } }
                section("Thread") {
                    Button { nav.open(.thread(paper.threadSlug)) } label: {
                        Text(store.threadTitle(paper.threadSlug)).lineLimit(1).padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).outlined(9)
                    }
                    .buttonStyle(.plain)
                }
                if !paper.contextNote.isEmpty { section("Why it's here") { Text(paper.contextNote).foregroundStyle(theme.mutedFg) } }
                if paper.rating > 0 { section("Rating") { Stars(rating: paper.rating) } }
                if !paper.published.isEmpty { section("Published") { Text(paper.published) } }
                if let quick = store.text("\(paper.folder)/notes.md")?.trimmingCharacters(in: .whitespacesAndNewlines), !quick.isEmpty {
                    section("Quick notes") { Text(quick).font(.system(size: 13, design: .monospaced)).foregroundStyle(theme.mutedFg).textSelection(.enabled) }
                }
                if !paper.abstract.isEmpty { section("Abstract") { Text(paper.abstract).lineSpacing(3).foregroundStyle(theme.mutedFg).textSelection(.enabled) } }
                let links = [paper.arxivUrl, paper.sourceUrl].filter { !$0.isEmpty } + paper.links
                if !links.isEmpty {
                    section("Links") {
                        ForEach(links, id: \.self) { link in
                            if let url = URL(string: link), ["https", "http"].contains(url.scheme ?? "") {
                                Button { openURL(url) } label: { Label((url.host ?? link).replacingOccurrences(of: "www.", with: ""), systemImage: "arrow.up.right.square").lineLimit(1).frame(minHeight: 44) }
                            }
                        }
                    }
                }
            }
            .font(.system(size: 14))
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 7) { SectionLabel(title); content() }
    }
}
