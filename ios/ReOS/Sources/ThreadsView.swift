import SwiftUI

struct ThreadsView: View {
    @EnvironmentObject private var library: Library
    @State private var showNewThread = false

    var body: some View {
        List {
            if let error = library.threadsError {
                Section { Text(error).foregroundStyle(.red) }
            }
            ForEach(library.threads) { thread in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        if thread.isInbox { Image(systemName: "tray").foregroundStyle(.secondary) }
                        Text(thread.meta.title).font(.body.weight(.medium))
                        Spacer()
                        if thread.meta.status != "active" {
                            Text(thread.meta.status.capitalized)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !thread.meta.question.isEmpty {
                        Text(thread.meta.question)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .overlay {
            if library.loadingThreads && library.threads.isEmpty { ProgressView() }
        }
        .navigationTitle("Threads")
        .toolbar {
            Button { showNewThread = true } label: { Image(systemName: "plus") }
                .accessibilityLabel("New thread")
        }
        .refreshable { await library.refreshThreads() }
        .task { if library.threads.isEmpty { await library.refreshThreads() } }
        .sheet(isPresented: $showNewThread) { NewThreadSheet() }
    }
}

struct NewThreadSheet: View {
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    var onCreate: (ThreadItem) -> Void = { _ in }

    @State private var title = ""
    @State private var question = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                    TextField("Question it explores (optional)", text: $question, axis: .vertical)
                        .lineLimit(2...5)
                } footer: {
                    Text("Threads organize papers by the question you're investigating.")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("New thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("Create", action: create)
                            .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func create() {
        saving = true
        Task {
            defer { saving = false }
            do {
                let thread = try await library.createThread(
                    title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                    question: question.trimmingCharacters(in: .whitespacesAndNewlines))
                onCreate(thread)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var session: Session
    @EnvironmentObject private var library: Library

    var body: some View {
        Form {
            Section("Google account") {
                LabeledContent("Signed in as", value: session.email ?? "—")
                Button("Sign out", role: .destructive) { session.signOut() }
            }
            Section {
                LabeledContent("Folder", value: library.rootName)
                Button("Choose another folder") { session.changeFolder() }
            } header: {
                Text("Library")
            } footer: {
                Text("Papers and threads you add here appear in Re:OS on your Mac once Google Drive syncs.")
            }
            Section {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            }
        }
        .navigationTitle("Settings")
    }
}
