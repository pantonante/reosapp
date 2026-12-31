import SwiftUI

/// Paste an arXiv link or id, check the paper, pick a thread, save.
struct AddPaperView: View {
    @EnvironmentObject private var library: Library

    @State private var input = ""
    @State private var lookup: Lookup = .idle
    @State private var threadSlug = inboxSlug
    @State private var contextNote = ""
    @State private var saving = false
    @State private var progress = ""
    @State private var saveError: String?
    @State private var saved: (title: String, thread: String)?
    @State private var showNewThread = false

    enum Lookup: Equatable {
        case idle
        case invalid
        case loading
        case found(FetchedPaper, existing: ExistingPaper?)
        case failed(String)
    }

    private var arxivId: String? { Arxiv.extractId(input) }

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("arXiv link or ID", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.search)
                    if input.isEmpty {
                        Button("Paste") { input = UIPasteboard.general.string ?? "" }
                    } else {
                        Button { input = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .foregroundStyle(.secondary)
                    }
                }
                lookupRow
            } header: {
                Text("Paper")
            } footer: {
                Text("arxiv.org and alphaxiv.org links work, or just the ID (2401.01234).")
            }

            Section("Thread") {
                Picker("Save to", selection: $threadSlug) {
                    ForEach(library.threads) { thread in
                        Text(thread.meta.title).tag(thread.slug)
                    }
                }
                Button {
                    showNewThread = true
                } label: {
                    Label("New thread…", systemImage: "plus")
                }
                TextField("Why it belongs here (optional)", text: $contextNote, axis: .vertical)
                    .lineLimit(1...4)
            }

            Section {
                Button(action: save) {
                    HStack {
                        Spacer()
                        if saving {
                            ProgressView().padding(.trailing, 6)
                            Text(progress)
                        } else {
                            Text("Add to \(threadTitle)").bold()
                        }
                        Spacer()
                    }
                }
                .disabled(!canSave)
                if let saveError {
                    Text(saveError).foregroundStyle(.red).font(.footnote)
                }
                if let saved {
                    Label("Saved “\(saved.title)” to \(saved.thread).", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.footnote)
                }
            }
        }
        .navigationTitle("Add paper")
        .task(id: arxivId) { await runLookup() }
        .task { if library.threads.isEmpty { await library.refreshThreads() } }
        .sheet(isPresented: $showNewThread) {
            NewThreadSheet { created in threadSlug = created.slug }
        }
    }

    @ViewBuilder
    private var lookupRow: some View {
        switch lookup {
        case .idle:
            EmptyView()
        case .invalid:
            Text("No arXiv ID found in that text.").foregroundStyle(.secondary).font(.footnote)
        case .loading:
            HStack { ProgressView(); Text("Looking up…").foregroundStyle(.secondary) }
        case .failed(let message):
            Text(message).foregroundStyle(.red).font(.footnote)
        case .found(let paper, let existing):
            VStack(alignment: .leading, spacing: 4) {
                Text(paper.title).font(.headline)
                Text(authorLine(paper.authors)).font(.subheadline).foregroundStyle(.secondary)
                Text([paper.arxivId, paper.publishedDate].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                if let existing {
                    Label("Already in \(title(of: existing.threadSlug))", systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var threadTitle: String { title(of: threadSlug) }

    private var canSave: Bool {
        guard !saving, case .found(_, let existing) = lookup else { return false }
        return existing == nil
    }

    private func title(of slug: String) -> String {
        library.threads.first { $0.slug == slug }?.meta.title ?? (slug == inboxSlug ? "Inbox" : slug)
    }

    private func authorLine(_ authors: [String]) -> String {
        authors.count > 3 ? "\(authors.prefix(3).joined(separator: ", ")) et al." : authors.joined(separator: ", ")
    }

    private func runLookup() async {
        saveError = nil
        guard !input.trimmingCharacters(in: .whitespaces).isEmpty else { lookup = .idle; return }
        guard let id = arxivId else { lookup = .invalid; return }
        saved = nil
        lookup = .loading
        do {
            async let paper = Arxiv.fetch(id)
            async let existing = library.findExisting(id)
            let (p, e) = try await (paper, existing)
            if Task.isCancelled { return }
            lookup = .found(p, existing: e)
        } catch {
            if Task.isCancelled { return }
            lookup = .failed(error.localizedDescription)
        }
    }

    private func save() {
        guard case .found(let paper, _) = lookup else { return }
        let slug = threadSlug
        let note = contextNote
        saving = true
        saveError = nil
        progress = "Downloading PDF…"
        Task {
            defer { saving = false }
            do {
                // A paper without a PDF is still worth saving (the Mac can attach one later).
                let pdf = try? await Arxiv.downloadPdf(paper.arxivId)
                try await library.addPaper(paper, pdf: pdf, to: slug, contextNote: note) { progress = $0 }
                saved = (paper.title, title(of: slug))
                input = ""
                contextNote = ""
                lookup = .idle
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}
