import Foundation
import SwiftUI

@MainActor
final class AppSession: ObservableObject {
    @Published var baseURL = ""
    @Published var token = ""
    @Published var currentBook: Book? {
        didSet {
            if oldValue?.id != currentBook?.id { bookContextID = UUID() }
        }
    }
    private(set) var bookContextID = UUID()
    @Published var selectedTab: WorkspaceTab = .chapters

    let notices: NoticeBus
    private let requestSession: URLSession

    init(notices: NoticeBus, requestSession: URLSession = .shared) {
        self.notices = notices
        self.requestSession = requestSession
    }

    var api: APIClient {
        APIClient(baseURL: baseURL, token: token, session: requestSession)
    }

    func bootstrap() async {
        #if DEBUG
        if DebugRuntimeConfiguration.isIsolated {
            // The validation configuration is all-or-nothing: never fill a
            // missing test value from the author's production keychain.
            baseURL = DebugRuntimeConfiguration.value(for: "LINOI_DEBUG_BASE_URL") ?? ""
            token = DebugRuntimeConfiguration.value(for: "LINOI_DEBUG_TOKEN") ?? ""
            return
        }
        #endif
        let migration = ConnectionEndpoint.migratedBaseURL(
            saved: UserDefaults.standard.string(forKey: "linoi.baseURL")
        )
        if migration.shouldPersist {
            UserDefaults.standard.set(migration.value, forKey: "linoi.baseURL")
        }
        let savedToken = KeychainStore.get("appToken")
        #if DEBUG
        baseURL = DebugRuntimeConfiguration.value(for: "LINOI_DEBUG_BASE_URL") ?? migration.value
        token = DebugRuntimeConfiguration.value(for: "LINOI_DEBUG_TOKEN") ?? savedToken
        #else
        baseURL = migration.value
        token = savedToken
        #endif
    }

    func saveConnection() {
        #if DEBUG
        if DebugRuntimeConfiguration.isIsolated { return }
        #endif
        UserDefaults.standard.set(baseURL, forKey: "linoi.baseURL")
        KeychainStore.set(token, for: "appToken")
    }

    func closeBook() {
        bookContextID = UUID()
        currentBook = nil
        selectedTab = .chapters
    }
}

struct EmptyMutationPayload: Encodable, Sendable {}
