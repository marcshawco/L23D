import SwiftData
import SwiftUI

@main
struct L23DApp: App {
    @State private var library = ScanLibrary()
    @State private var systemStatus = SystemStatus()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                switch library.state {
                case .ready(let container, let reconstruction):
                    RootView()
                        .environment(reconstruction)
                        .environment(systemStatus)
                        .modelContainer(container)
                case .failed(let message):
                    LibraryProblemView(library: library, message: message)
                case .rebuilding:
                    ProgressView("Rebuilding your library…")
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    systemStatus.refresh()
                } else {
                    library.backUp()
                }
            }
        }
    }
}

/// Shown instead of crashing when the library file can't be opened.
struct LibraryProblemView: View {
    let library: ScanLibrary
    let message: String
    @State private var confirmRebuild = false

    var body: some View {
        ContentUnavailableView {
            Label("Your library didn't open", systemImage: "exclamationmark.triangle")
        } description: {
            Text("Your photos and 3D models are still on this iPhone. Try again first. If that doesn't work, L23D can rebuild the list of scans from them.")
            Text(message).font(.footnote)
        } actions: {
            Button("Try Again") { library.open() }
                .buttonStyle(.borderedProminent)
            Button("Rebuild Library") { confirmRebuild = true }
        }
        .confirmationDialog("Rebuild the library?", isPresented: $confirmRebuild, titleVisibility: .visible) {
            Button("Rebuild Library") { Task { await library.rebuild() } }
        } message: {
            Text("No photos or models are deleted. Some scan names may go back to the date they were made.")
        }
    }
}
