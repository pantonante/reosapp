import SwiftUI
import GoogleSignIn

@main
struct ReOSApp: App {
    @StateObject private var session = Session()

    var body: some Scene {
        WindowGroup {
            // iPad: read the library (Sources/Reader). iPhone: add papers to it.
            if UIDevice.current.userInterfaceIdiom == .pad {
                ReaderRootView()
            } else {
                RootView()
                    .environmentObject(session)
                    .onOpenURL { GIDSignIn.sharedInstance.handle($0) }
                    .task { await session.restore() }
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var session: Session

    var body: some View {
        switch session.phase {
        case .loading:
            ProgressView()
        case .signedOut:
            SignInView()
        case .needsFolder:
            NavigationStack { FolderPickerView() }
        case .ready:
            if let library = session.library {
                MainView().environmentObject(library)
            }
        }
    }
}

struct SignInView: View {
    @EnvironmentObject private var session: Session
    @State private var working = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "books.vertical")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.tint)
            VStack(spacing: 8) {
                Text("Re:OS").font(.largeTitle.bold())
                Text("Save papers to your library from your phone.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
            if let error = session.error {
                Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            Button {
                working = true
                Task { await session.signIn(); working = false }
            } label: {
                Label("Sign in with Google", systemImage: "person.crop.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(working)
            Text("Re:OS reads and writes your library folder in Google Drive.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
    }
}

/// Pick the Drive folder that holds the library (the Mac app's papers folder).
struct FolderPickerView: View {
    @EnvironmentObject private var session: Session
    @State private var folders: [DriveFile] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        List {
            Section {
                if loading {
                    ProgressView()
                } else if folders.isEmpty {
                    Text("No folders in My Drive.").foregroundStyle(.secondary)
                }
                ForEach(folders) { folder in
                    Button {
                        session.chooseFolder(folder)
                    } label: {
                        HStack {
                            Label(folder.name, systemImage: "folder")
                            Spacer()
                            if folder.name.lowercased() == "reos" {
                                Text("Likely").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
            } header: {
                Text("My Drive")
            } footer: {
                Text("Choose the folder Re:OS uses on your Mac (the one with a threads folder inside).")
            }
            if let error {
                Section { Text(error).foregroundStyle(.red) }
            }
            Section {
                Button("Sign out", role: .destructive) { session.signOut() }
            }
        }
        .navigationTitle("Library folder")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let q = "'root' in parents and mimeType = \(DriveClient.quote(DriveClient.folderMime)) and trashed = false"
            folders = try await session.drive.list(q).sorted {
                let a = $0.name.lowercased() == "reos", b = $1.name.lowercased() == "reos"
                return a != b ? a : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct MainView: View {
    var body: some View {
        TabView {
            NavigationStack { AddPaperView() }
                .tabItem { Label("Add", systemImage: "plus.circle") }
            NavigationStack { ThreadsView() }
                .tabItem { Label("Threads", systemImage: "square.stack") }
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}
