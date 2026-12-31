import SwiftUI

struct ScreenHeader: View {
    @Environment(\.theme) private var theme
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 26, weight: .light, design: .monospaced)).kerning(-0.8).accessibilityAddTraits(.isHeader)
            if !subtitle.isEmpty { Text(subtitle).foregroundStyle(theme.mutedFg) }
        }
    }
}

struct ScreenScroll<Content: View>: View {
    @EnvironmentObject private var store: ReaderStore
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) { content }.padding(30).frame(maxWidth: .infinity, alignment: .leading)
        }
        .pullToRefresh()
    }
}

/// Pull down to sync; says so when that fails.
private struct PullToRefresh: ViewModifier {
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme
    @State private var error: String?
    func body(content: Content) -> some View {
        content
            .refreshable { error = await store.refresh() }
            .overlay(alignment: .bottom) {
                if let error {
                    Text("Couldn't sync: \(error)").font(.system(size: 14)).foregroundStyle(theme.red)
                        .padding(14).panel().padding(18)
                        .task(id: error) { try? await Task.sleep(for: .seconds(6)); self.error = nil }
                }
            }
    }
}

extension View {
    func pullToRefresh() -> some View { modifier(PullToRefresh()) }
}

struct EmptyNote: View {
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme
    let text: String
    var body: some View {
        Text(store.syncing && store.snapshot.papers.isEmpty ? "Loading your library…" : text)
            .foregroundStyle(theme.mutedFg).frame(maxWidth: .infinity).padding(.vertical, 70).outlined()
    }
}

struct FilterField: View {
    @Environment(\.theme) private var theme
    let prompt: String
    @Binding var text: String
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(theme.mutedFg)
            TextField(prompt, text: $text).autocorrectionDisabled().textInputAutocapitalization(.never)
        }
        .padding(.horizontal, 12).frame(height: 44).frame(maxWidth: 360).background(theme.bg).outlined()
    }
}

struct PaperCardView: View {
    @Environment(\.theme) private var theme
    let paper: ReaderPaper
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    StatusDot(status: paper.status)
                    Text(paper.id).font(.system(size: 13, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    if !paper.published.isEmpty { Text("· \(paper.published)").font(.system(size: 13)).fixedSize() }
                    Spacer(minLength: 0)
                    if paper.rating > 0 { Stars(rating: paper.rating).fixedSize() }
                }
                .foregroundStyle(theme.mutedFg)
                Text(paper.title).font(.system(size: 16, weight: .medium)).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                Text(paper.byline).font(.system(size: 14)).foregroundStyle(theme.mutedFg).lineLimit(1)
                HStack(spacing: 6) {
                    ForEach(paper.categories.prefix(3), id: \.self) { Badge(text: $0) }
                    if paper.queuedAt != nil, paper.dueDate != nil {
                        Label(Due.label(paper.dueDate), systemImage: "calendar").font(.system(size: 12)).fixedSize()
                            .foregroundStyle(Due.group(paper.dueDate) < 2 ? theme.amber : theme.mutedFg)
                    }
                }
                .frame(minHeight: 24)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.card)
            .outlined()
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}

struct PaperGrid: View {
    @EnvironmentObject private var nav: ReaderNav
    let papers: [ReaderPaper]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 10)], spacing: 10) {
            ForEach(papers) { paper in PaperCardView(paper: paper) { nav.open(.paper(paper.id)) } }
        }
    }
}

struct PaperRow: View {
    @Environment(\.theme) private var theme
    let paper: ReaderPaper
    let detail: String?
    let trailing: (text: String, color: Color)?
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                StatusDot(status: paper.status)
                VStack(alignment: .leading, spacing: 2) {
                    Text(paper.title).fontWeight(.medium).lineLimit(1)
                    if let detail { Text(detail).font(.system(size: 13)).foregroundStyle(theme.mutedFg).lineLimit(1) }
                }
                Spacer(minLength: 0)
                if let trailing { Text(trailing.text).font(.system(size: 13)).foregroundStyle(trailing.color) }
            }
            .padding(.horizontal, 14).padding(.vertical, 10).frame(minHeight: 56).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct PaperListScreen: View {
    let title: String
    let subtitle: String
    let papers: [ReaderPaper]
    let empty: String
    @State private var query = ""
    var body: some View {
        let shown = papers.filter { $0.matches(query) }
        ScreenScroll {
            ScreenHeader(title: title, subtitle: subtitle)
            if papers.isEmpty { EmptyNote(text: empty) } else {
                FilterField(prompt: "Filter title, authors, arXiv ID…", text: $query)
                if shown.isEmpty { EmptyNote(text: "No papers match.") } else { PaperGrid(papers: shown) }
            }
        }
    }
}

struct ThreadsScreen: View {
    @EnvironmentObject private var store: ReaderStore
    @EnvironmentObject private var nav: ReaderNav
    @Environment(\.theme) private var theme
    @State private var query = ""

    private func matches(_ t: ReaderThread) -> Bool {
        query.isEmpty || "\(t.title) \(t.question)".localizedCaseInsensitiveContains(query) || store.subThreads(of: t.id).contains(where: matches)
    }

    var body: some View {
        let all = store.snapshot.threads.filter { $0.status != "archived" && $0.id != inboxSlug }
        let ids = Set(all.map(\.id))
        let roots = all.filter { $0.parentId == nil || !ids.contains($0.parentId!) }
        let subs = all.count - roots.count
        ScreenScroll {
            ScreenHeader(title: "Threads", subtitle: "\(roots.count) thread\(roots.count == 1 ? "" : "s")" + (subs > 0 ? " · \(subs) sub-thread\(subs == 1 ? "" : "s")" : ""))
            if roots.isEmpty { EmptyNote(text: "No threads yet.") } else {
                FilterField(prompt: "Filter threads & sub-threads…", text: $query)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 10, alignment: .top)], spacing: 10) {
                    ForEach(roots.filter(matches)) { ThreadCard(thread: $0) }
                }
            }
        }
    }
}

private struct ThreadCard: View {
    @EnvironmentObject private var store: ReaderStore
    @EnvironmentObject private var nav: ReaderNav
    @Environment(\.theme) private var theme
    let thread: ReaderThread

    /// The whole tree below the thread, flattened with its depth.
    private var rows: [(ReaderThread, Int)] {
        var seen: Set<String> = [thread.id]
        func walk(_ id: String, _ depth: Int) -> [(ReaderThread, Int)] {
            store.subThreads(of: id).flatMap { t in seen.insert(t.id).inserted ? [(t, depth)] + walk(t.id, depth + 1) : [] }
        }
        return walk(thread.id, 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { nav.open(.thread(thread.id)) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 9) { StatusDot(status: thread.status); Text(thread.title).font(.system(size: 16, weight: .medium)).lineLimit(1) }
                    if !thread.question.isEmpty {
                        Text(thread.question).font(.system(size: 14)).foregroundStyle(theme.mutedFg).lineLimit(2).multilineTextAlignment(.leading).padding(.leading, 16)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading).contentShape(Rectangle())
            }
            ForEach(rows, id: \.0.id) { sub, depth in
                Button { nav.open(.thread(sub.id)) } label: {
                    HStack(spacing: 9) {
                        StatusDot(status: sub.status)
                        Text(sub.title).font(.system(size: 14)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(store.papers(in: sub.id).count)").font(.system(size: 12, design: .monospaced)).foregroundStyle(theme.mutedFg)
                    }
                    .padding(.leading, 12).frame(minHeight: 44).contentShape(Rectangle())
                    .overlay(alignment: .leading) { theme.border.frame(width: 1) }
                    .padding(.leading, 8 + CGFloat(depth) * 14)
                }
            }
            Spacer(minLength: 0)
            let n = store.papers(in: thread.id).count
            Text("\(n) paper\(n == 1 ? "" : "s")").font(.system(size: 13)).foregroundStyle(theme.mutedFg).padding(.top, 6)
        }
        .buttonStyle(.plain)
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top) // as tall as the tallest card in its row
        .background(theme.card)
        .outlined()
    }
}

struct ThreadScreen: View {
    @EnvironmentObject private var store: ReaderStore
    @EnvironmentObject private var nav: ReaderNav
    @Environment(\.theme) private var theme
    let thread: ReaderThread
    @State private var showNotes = false
    @State private var query = ""

    var body: some View {
        let papers = store.papers(in: thread.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                ScreenHeader(title: thread.title, subtitle: thread.question)
                Spacer(minLength: 0)
                Segments(options: [(false, "Papers", "doc.text"), (true, "Notes", "text.book.closed")], selection: $showNotes)
            }
            .padding([.horizontal, .top], 30).padding(.bottom, 16)
            let subs = store.subThreads(of: thread.id)
            if !subs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        SectionLabel("Sub-threads")
                        ForEach(subs) { sub in
                            Button { nav.open(.thread(sub.id)) } label: {
                                HStack(spacing: 8) {
                                    StatusDot(status: sub.status)
                                    Text(sub.title).font(.system(size: 14))
                                    Text("\(store.papers(in: sub.id).count)").font(.system(size: 12, design: .monospaced)).foregroundStyle(theme.mutedFg)
                                }
                                .padding(.horizontal, 12).frame(height: 44).outlined(9)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 30)
                }
                .padding(.bottom, 16)
            }
            if showNotes {
                theme.border.opacity(0.7).frame(height: 1)
                NotesPane(folder: "threads/\(thread.id)", empty: "No notes in this thread.\nNotes you write on your Mac appear here.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if papers.isEmpty { EmptyNote(text: "No papers in this thread.") } else {
                            FilterField(prompt: "Filter title, authors, arXiv ID…", text: $query)
                            PaperGrid(papers: papers.filter { $0.matches(query) })
                        }
                    }
                    .padding(.horizontal, 30).padding(.bottom, 30)
                }
                .pullToRefresh()
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

struct QueueScreen: View {
    @EnvironmentObject private var store: ReaderStore
    @EnvironmentObject private var nav: ReaderNav
    @Environment(\.theme) private var theme

    var body: some View {
        let queued = store.snapshot.papers.filter { $0.queuedAt != nil }
            .sorted { ($0.dueDate ?? "9999", $0.queuedAt ?? "") < ($1.dueDate ?? "9999", $1.queuedAt ?? "") }
        let groups = Dictionary(grouping: queued) { Due.group($0.dueDate) }
        ScreenScroll {
            ScreenHeader(title: "Queue", subtitle: "Papers to read soon · \(queued.count) queued")
            if queued.isEmpty { EmptyNote(text: "Nothing queued. Add papers to the Queue on your Mac.") }
            ForEach(groups.keys.sorted(), id: \.self) { group in
                VStack(alignment: .leading, spacing: 9) {
                    SectionLabel(Due.groups[group])
                    VStack(spacing: 0) {
                        ForEach(Array((groups[group] ?? []).enumerated()), id: \.element.id) { i, paper in
                            if i > 0 { theme.border.opacity(0.5).frame(height: 1) }
                            PaperRow(paper: paper, detail: "\(store.threadTitle(paper.threadSlug)) · \(paper.byline)",
                                     trailing: (Due.label(paper.dueDate), group == 0 ? theme.red : group == 1 ? theme.amber : theme.mutedFg)) { nav.open(.paper(paper.id)) }
                        }
                    }
                    .outlined()
                }
            }
        }
    }
}

struct ArchiveScreen: View {
    @EnvironmentObject private var store: ReaderStore
    var body: some View {
        let threads = store.snapshot.threads.filter { $0.status == "archived" }
        ScreenScroll {
            ScreenHeader(title: "Archive", subtitle: "Finished threads")
            if threads.isEmpty { EmptyNote(text: "No archived threads.") }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 10, alignment: .top)], spacing: 10) {
                ForEach(threads) { ThreadCard(thread: $0) }
            }
        }
    }
}

struct ReaderSettingsScreen: View {
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme
    @AppStorage("reader.theme") private var selected = ReaderTheme.dracula
    let changeLibrary: () -> Void

    var body: some View {
        ScreenScroll {
            ScreenHeader(title: "Settings", subtitle: "Re:OS for iPad reads your library. It never changes it.")
            section("Theme") {
                HStack(spacing: 10) {
                    ForEach(ReaderTheme.allCases) { t in
                        Button { selected = t } label: {
                            VStack(alignment: .leading, spacing: 9) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Capsule().fill(t.fg).frame(width: 78, height: 7)
                                    Capsule().fill(t.accent).frame(width: 46, height: 7)
                                }
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(t.bg).outlined(8)
                                Text(t.label).font(.system(size: 14, weight: .medium))
                            }
                            .padding(12)
                            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(t == selected ? theme.accent : theme.border, lineWidth: t == selected ? 1.5 : 1))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel(t.label).accessibilityAddTraits(t == selected ? .isSelected : [])
                    }
                }
            }
            section("Library") {
                VStack(spacing: 0) {
                    row("Storage", store.settings?.endpoint ?? "")
                    line
                    row("Bucket", store.settings?.bucket ?? "")
                    line
                    button(store.syncing ? "Syncing…" : "Sync now", store.lastSync.map { "Last synced \($0.formatted(.relative(presentation: .named)))" } ?? "Not synced yet") { Task { await store.sync() } }
                        .disabled(store.syncing)
                    if let error = store.syncError {
                        Text("Couldn't sync: \(error)").font(.system(size: 13)).foregroundStyle(theme.red)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 12)
                    }
                    line
                    button("Change library…", "", action: changeLibrary)
                }
                .outlined()
            }
            section("Offline") {
                VStack(spacing: 0) {
                    row("Summaries and notes", "Always on this iPad")
                    line
                    row("Pen notes", "Saved on this iPad only")
                    line
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("PDFs")
                            if store.keepAllOffline {
                                Text(store.pendingFiles == 0 ? "All downloaded" : "\(store.pendingFiles) files to go").font(.system(size: 13)).foregroundStyle(theme.mutedFg)
                            }
                        }
                        Spacer()
                        Segments(options: [(false, "When opened", nil), (true, "Whole library", nil)], selection: $store.keepAllOffline)
                    }
                    .padding(.leading, 14).padding(.trailing, 8).frame(minHeight: 60)
                }
                .outlined()
            }
        }
    }

    private var line: some View { theme.border.opacity(0.5).frame(height: 1) }
    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 9) { SectionLabel(title); content() }.frame(maxWidth: 720)
    }
    private func row(_ name: String, _ value: String) -> some View {
        HStack { Text(name); Spacer(); Text(value).font(.system(size: 14)).foregroundStyle(theme.mutedFg).lineLimit(1) }.padding(.horizontal, 14).frame(minHeight: 52)
    }
    private func button(_ name: String, _ value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack { Text(name).foregroundStyle(theme.accent); Spacer(); Text(value).font(.system(size: 14)).foregroundStyle(theme.mutedFg) }
                .padding(.horizontal, 14).frame(minHeight: 52).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ConnectView: View {
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme
    let cancel: (() -> Void)?
    @State private var endpoint = ""
    @State private var bucket = ""
    @State private var keyId = ""
    @State private var secret = ""
    @State private var region = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ScreenHeader(title: "Re:OS", subtitle: "Connect the library your Mac uses. The values are in Settings on your Mac.")
                field("Endpoint", "s3.us-west-004.backblazeb2.com", $endpoint).keyboardType(.URL)
                field("Bucket", "Bucket name", $bucket)
                field("Key ID", "Key ID", $keyId)
                field("Application key", "Stored in the iPad Keychain", $secret, secure: true)
                field("Region (optional)", "Found from the endpoint", $region)
                if let error { Text(error).font(.system(size: 14)).foregroundStyle(theme.red) }
                Button(action: connect) {
                    Text(working ? "Checking…" : "Open library").fontWeight(.medium).foregroundStyle(theme.bg)
                        .frame(maxWidth: .infinity).frame(height: 48).background(theme.fg, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain).disabled(!ready).opacity(ready ? 1 : 0.4)
                Text("Use a read-only key. This app only needs to read.").font(.system(size: 13)).foregroundStyle(theme.mutedFg)
                if let cancel { Button("Cancel", action: cancel).frame(minHeight: 44) }
            }
            .padding(34)
            .frame(width: 470)
            .panel()
            .padding(.vertical, 40)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
        .onAppear {
            guard let s = store.settings else { return }
            endpoint = s.endpoint; bucket = s.bucket; keyId = s.accessKeyId; region = s.region
        }
    }

    private var ready: Bool { !working && ![endpoint, bucket, keyId, secret].contains { trim($0).isEmpty } }
    private func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder private func field(_ label: String, _ prompt: String, _ text: Binding<String>, secure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 14, weight: .medium)).accessibilityHidden(true)
            Group { if secure { SecureField(prompt, text: text) } else { TextField(prompt, text: text) } }
                .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityLabel(label)
                .padding(.horizontal, 13).frame(height: 46).background(theme.bg).outlined(10)
        }
    }

    private func connect() {
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                try await store.connect(S3Settings(endpoint: trim(endpoint), region: trim(region), bucket: trim(bucket), accessKeyId: trim(keyId)), secret: trim(secret))
                cancel?()
            } catch { self.error = error.localizedDescription }
        }
    }
}
