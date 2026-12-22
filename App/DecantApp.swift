import SwiftData
import SwiftUI

@main
struct DecantApp: App {
    let container: ModelContainer

    init() {
        container = Demo.isOn ? Demo.container() : DecantApp.makeContainer()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .task { await SelfTest.runIfRequested(container: container) }
        }
        .modelContainer(container)
    }

    private static func makeContainer() -> ModelContainer {
        do {
            return try ModelContainer(for: Wine.self)
        } catch {
            // Never lose the app to a storage problem; fall back to a temporary store and say so on every screen (RootView).
            AppState.shared.storageProblem = error.localizedDescription
            return try! ModelContainer(for: Wine.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        }
    }
}

enum AppTab: Hashable {
    case cellar, tasted, scan, search
}

@MainActor
@Observable
final class AppState {
    static let shared = AppState()
    var tab: AppTab = Demo.startTab
    var showSettings = Demo.startWithSettings
    var storageProblem: String?
    private init() {}
}

struct RootView: View {
    @State private var app = AppState.shared
    @State private var showStorageAlert = false
    @State private var shownStorageAlert = false

    var body: some View {
        VStack(spacing: 0) {
            // Above the tabs, not over them, so it never covers Settings, Sort or +.
            if app.storageProblem != nil {
                Label("Decant couldn't open your wines. Nothing has been deleted, but anything you add now won't be kept. Close Decant fully and open it again, or restart your iPhone.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.yellow.opacity(0.3))
                    .background(Color(.systemBackground))
            }
            TabView(selection: $app.tab) {
                Tab("Cellar", systemImage: "square.stack.3d.up.fill", value: AppTab.cellar) {
                    WineListView(status: .cellar)
                }
                Tab("Tasted", systemImage: "wineglass.fill", value: AppTab.tasted) {
                    WineListView(status: .tasted)
                }
                Tab("Scan", systemImage: "camera.viewfinder", value: AppTab.scan) {
                    ScanView()
                }
                Tab("Vinous", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                    VinousSearchView()
                }
            }
        }
        .alert("Your wines couldn't be opened", isPresented: $showStorageAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Nothing has been deleted, but anything you add now won't be kept. Close Decant fully and open it again, or restart your iPhone.")
        }
        .onAppear {
            guard !shownStorageAlert else { return }
            shownStorageAlert = true
            showStorageAlert = app.storageProblem != nil
        }
        .sheet(isPresented: $app.showSettings) {
            SettingsView()
        }
    }
}
