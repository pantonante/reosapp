import SwiftUI
import GoogleSignIn

/// Google sign-in and the chosen library folder. GoogleSignIn keeps the
/// tokens in the Keychain; the folder choice lives in UserDefaults.
@MainActor
final class Session: ObservableObject {
    enum Phase { case loading, signedOut, needsFolder, ready }

    static let driveScope = "https://www.googleapis.com/auth/drive"
    private static let folderIdKey = "libraryFolderId"
    private static let folderNameKey = "libraryFolderName"

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var email: String?
    @Published private(set) var library: Library?
    @Published var error: String?

    private var user: GIDGoogleUser?
    private(set) lazy var drive = DriveClient { [weak self] in
        guard let self else { throw DriveError.http(401, "") }
        return try await self.accessToken()
    }

    func restore() async {
        do {
            let user = try await GIDSignIn.sharedInstance.restorePreviousSignIn()
            await didSignIn(user)
        } catch {
            phase = .signedOut
        }
    }

    func signIn() async {
        guard let presenter = UIApplication.shared.topViewController else { return }
        error = nil
        do {
            let result = try await GIDSignIn.sharedInstance.signIn(
                withPresenting: presenter, hint: nil, additionalScopes: [Self.driveScope])
            await didSignIn(result.user)
        } catch {
            if (error as NSError).code != GIDSignInError.canceled.rawValue {
                self.error = error.localizedDescription
            }
        }
    }

    func signOut() {
        GIDSignIn.sharedInstance.signOut()
        user = nil
        email = nil
        library = nil
        phase = .signedOut
    }

    func chooseFolder(_ folder: DriveFile) {
        UserDefaults.standard.set(folder.id, forKey: Self.folderIdKey)
        UserDefaults.standard.set(folder.name, forKey: Self.folderNameKey)
        openLibrary()
    }

    func changeFolder() {
        UserDefaults.standard.removeObject(forKey: Self.folderIdKey)
        library = nil
        phase = .needsFolder
    }

    private func didSignIn(_ user: GIDGoogleUser) async {
        var user = user
        // Ask again if Drive access wasn't granted (e.g. unticked on the consent screen).
        if !(user.grantedScopes ?? []).contains(Self.driveScope) {
            guard let presenter = UIApplication.shared.topViewController else { return }
            do {
                user = try await user.addScopes([Self.driveScope], presenting: presenter).user
            } catch {
                self.error = "Re:OS needs access to Google Drive to save papers."
                GIDSignIn.sharedInstance.signOut()
                phase = .signedOut
                return
            }
        }
        self.user = user
        email = user.profile?.email
        openLibrary()
    }

    private func openLibrary() {
        guard let id = UserDefaults.standard.string(forKey: Self.folderIdKey) else {
            phase = .needsFolder
            return
        }
        let name = UserDefaults.standard.string(forKey: Self.folderNameKey) ?? "Library"
        library = Library(drive: drive, rootId: id, rootName: name)
        phase = .ready
    }

    private func accessToken() async throws -> String {
        guard let user else { throw DriveError.http(401, "") }
        return try await user.refreshTokensIfNeeded().accessToken.tokenString
    }
}

extension UIApplication {
    /// The view controller to present Google sign-in from.
    var topViewController: UIViewController? {
        let window = connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
