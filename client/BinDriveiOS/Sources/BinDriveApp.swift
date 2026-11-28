import SwiftUI

@main struct BinDriveApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .task { await model.start() }
                .onChange(of: scenePhase) {
                    if scenePhase == .active {
                        Task { await model.start() }
                    } else if scenePhase == .background {
                        model.enteredBackground()
                    }
                }
        }
    }
}
