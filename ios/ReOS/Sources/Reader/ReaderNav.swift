import SwiftUI

/// What is on screen and which tabs are open. Restored on the next launch.
@MainActor
final class ReaderNav: ObservableObject {
    enum Screen: Codable, Hashable {
        case inbox, threads, queue, library, archive, settings
        case thread(String)
        case paper(String)
    }
    enum Mode: String, Codable { case pdf, summary, notes }

    @Published var screen: Screen { didSet { save() } }
    @Published private(set) var tabs: [Screen] { didSet { save() } }
    @Published var mode: Mode { didSet { save() } }
    @Published var searching = false
    @Published var fullScreen = false

    private struct Saved: Codable { var screen: Screen; var tabs: [Screen]; var mode: Mode }

    init() {
        let saved = UserDefaults.standard.data(forKey: "reader.nav").flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        screen = saved?.screen ?? .inbox
        tabs = saved?.tabs ?? []
        mode = saved?.mode ?? .pdf
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(Saved(screen: screen, tabs: tabs, mode: mode)), forKey: "reader.nav")
    }

    func open(_ target: Screen) {
        searching = false
        fullScreen = false
        switch target {
        case .thread(inboxSlug): screen = .inbox; return
        case .paper, .thread: if !tabs.contains(target) { tabs.append(target) }
        default: break
        }
        screen = target
    }

    func close(_ tab: Screen) {
        guard let i = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: i)
        guard screen == tab else { return }
        fullScreen = false
        screen = tabs.isEmpty ? .inbox : tabs[max(0, i - 1)]
    }

    /// Drops tabs whose paper or thread is gone from the library.
    func prune(_ store: ReaderStore) {
        for tab in tabs {
            switch tab {
            case .paper(let id): if store.paper(id) == nil { close(tab) }
            case .thread(let id): if store.thread(id) == nil { close(tab) }
            default: break
            }
        }
    }
}
