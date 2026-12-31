import SwiftUI

/// The iPad app: reads the library, writes only pen notes kept on this iPad.
struct ReaderRootView: View {
    @StateObject private var store = ReaderStore()
    @StateObject private var nav = ReaderNav()
    @AppStorage("reader.theme") private var theme = ReaderTheme.dracula
    @Environment(\.scenePhase) private var phase
    @State private var connecting = false

    var body: some View {
        ZStack {
            theme.bg.ignoresSafeArea()
            RadialGradient(colors: [theme.glow, .clear], center: .topLeading, startRadius: 0, endRadius: 900).ignoresSafeArea()
            if store.settings == nil {
                ConnectView(cancel: nil)
            } else {
                shell
            }
        }
        .font(.system(size: 15))
        .foregroundStyle(theme.fg)
        .tint(theme.accent)
        .environment(\.theme, theme)
        .environmentObject(store)
        .environmentObject(nav)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .sheet(isPresented: $connecting) {
            ConnectView { connecting = false }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.bg)
                .font(.system(size: 15)).foregroundStyle(theme.fg)
                .environment(\.theme, theme)
                .environmentObject(store)
                .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .onChange(of: phase, initial: true) { if phase == .active { Task { await store.sync() } } }
        .onChange(of: store.revision) { nav.prune(store) }
    }

    private var shell: some View {
        HStack(spacing: 8) {
            if !nav.fullScreen { Rail() }
            VStack(spacing: 0) {
                if !nav.fullScreen {
                    if !nav.tabs.isEmpty { TabStrip(); line }
                    Crumbs()
                    line
                }
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .panel()
        }
        .padding([.horizontal, .bottom], 8)
        .padding(.top, 4)
        .overlay { if nav.searching { SearchOverlay() } }
    }

    private var line: some View { theme.border.opacity(0.7).frame(height: 1) }

    @ViewBuilder private var content: some View {
        switch nav.screen {
        case .inbox: PaperListScreen(title: "Inbox", subtitle: "Papers not yet in a thread", papers: store.papers(in: inboxSlug), empty: "The Inbox is empty.").id("inbox")
        case .library: PaperListScreen(title: "Library", subtitle: "\(store.snapshot.papers.count) papers", papers: store.snapshot.papers, empty: "No papers yet.").id("library")
        case .threads: ThreadsScreen()
        case .queue: QueueScreen()
        case .archive: ArchiveScreen()
        case .settings: ReaderSettingsScreen { connecting = true }
        case .thread(let id):
            if let thread = store.thread(id) { ThreadScreen(thread: thread).id(id) } else { missing }
        case .paper(let id):
            if let paper = store.paper(id) { PaperScreen(paper: paper).id(id) } else { missing }
        }
    }

    private var missing: some View {
        Text(store.syncing ? "Loading…" : "This is no longer in your library.").foregroundStyle(theme.mutedFg)
    }
}

private struct Rail: View {
    @EnvironmentObject private var nav: ReaderNav
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 5) {
            IconButton(icon: "magnifyingglass", label: "Search") { nav.searching = true }
                .keyboardShortcut("k", modifiers: .command)
            theme.border.frame(width: 26, height: 1).padding(.vertical, 3)
            item("tray", "Inbox", .inbox)
            item("square.3.layers.3d", "Threads", .threads, also: { if case .thread = nav.screen { return true }; return false }())
            item("checklist", "Queue", .queue, badge: store.snapshot.papers.contains { $0.queuedAt != nil && Due.group($0.dueDate) < 2 })
            item("books.vertical", "Library", .library)
            item("archivebox", "Archive", .archive)
            Spacer()
            item("gearshape", "Settings", .settings, badge: store.syncError != nil)
        }
        .padding(.vertical, 8)
        .frame(width: 60)
        .panel()
    }

    private func item(_ icon: String, _ label: String, _ screen: ReaderNav.Screen, also: Bool = false, badge: Bool = false) -> some View {
        IconButton(icon: icon, label: label, look: nav.screen == screen || also ? .selected : .plain, badge: badge) { nav.open(screen) }
    }
}

private struct TabStrip: View {
    @EnvironmentObject private var nav: ReaderNav
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) { ForEach(nav.tabs, id: \.self) { tab($0).id($0) } }.padding(.horizontal, 8)
            }
            .frame(height: 48)
            .onChange(of: nav.screen, initial: true) { proxy.scrollTo(nav.screen) }
        }
    }

    private func tab(_ tab: ReaderNav.Screen) -> some View {
        var title = "", status = ""
        switch tab {
        case .paper(let id): title = store.paper(id)?.title ?? id; status = store.paper(id)?.status ?? ""
        case .thread(let id): title = store.threadTitle(id); status = store.thread(id)?.status ?? ""
        default: break
        }
        let on = nav.screen == tab
        return HStack(spacing: 0) {
            Button { nav.open(tab) } label: {
                HStack(spacing: 8) {
                    StatusDot(status: status)
                    Text(title).font(.system(size: 13)).lineLimit(1).frame(maxWidth: 150, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                }
                .padding(.leading, 11).frame(height: 40).contentShape(Rectangle())
            }
            Button { nav.close(tab) } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .medium)).frame(width: 34, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("Close \(title)")
        }
        .buttonStyle(.plain)
        .foregroundStyle(on ? theme.fg : theme.mutedFg)
        .background(on ? theme.muted : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

private struct Crumbs: View {
    @EnvironmentObject private var nav: ReaderNav
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 7) {
            ForEach(Array(parents.enumerated()), id: \.offset) { _, crumb in
                Button(crumb.0) { nav.open(crumb.1) }.buttonStyle(.plain).foregroundStyle(theme.mutedFg).fixedSize()
                Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(theme.mutedFg)
            }
            Text(here).lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.system(size: 13, design: .monospaced))
        .padding(.horizontal, 18)
        .frame(height: 36)
    }

    private var here: String {
        switch nav.screen {
        case .paper(let id): return store.paper(id)?.title ?? id
        case .thread(let id): return store.threadTitle(id)
        default: return "\(nav.screen)".capitalized
        }
    }

    private var parents: [(String, ReaderNav.Screen)] {
        switch nav.screen {
        case .paper(let id): return store.paper(id).map { [(store.threadTitle($0.threadSlug), .thread($0.threadSlug))] } ?? []
        case .thread(let id):
            if let p = store.thread(id)?.parentId, let parent = store.thread(p) { return [(parent.title, .thread(p))] }
            return [("Threads", .threads)]
        default: return []
        }
    }
}

private struct SearchOverlay: View {
    @EnvironmentObject private var nav: ReaderNav
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.theme) private var theme
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        let results = store.snapshot.papers.filter { $0.matches(query) }.prefix(50)
        ZStack(alignment: .top) {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture { nav.searching = false }.accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: 11) {
                    Image(systemName: "magnifyingglass").foregroundStyle(theme.mutedFg)
                    TextField("Search papers…", text: $query).font(.system(size: 17)).focused($focused).autocorrectionDisabled()
                        .submitLabel(.go).onSubmit { if let first = results.first { nav.open(.paper(first.id)) } }
                    IconButton(icon: "xmark", label: "Close search") { nav.searching = false }.keyboardShortcut(.cancelAction)
                }
                .padding(.leading, 16).padding(.trailing, 6).frame(height: 56)
                theme.border.frame(height: 1)
                if results.isEmpty {
                    Text("No papers match.").foregroundStyle(theme.mutedFg).padding(26)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(results) { paper in
                                PaperRow(paper: paper, detail: nil, trailing: nil) { nav.open(.paper(paper.id)) }
                                theme.border.opacity(0.5).frame(height: 1)
                            }
                        }
                    }
                    .frame(maxHeight: 430)
                }
            }
            .panel()
            .frame(maxWidth: 600)
            .padding(.top, 60)
        }
        .onAppear { focused = true }
    }
}
