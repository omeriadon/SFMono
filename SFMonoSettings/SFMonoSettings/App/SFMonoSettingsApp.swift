import SwiftUI

@main
struct SFMonoSettingsApp: App {
    var body: some Scene {
        WindowGroup {
            FontSelectionView()
        }
        .windowResizability(.contentSize)
    }
}
