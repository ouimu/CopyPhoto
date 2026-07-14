import SwiftUI
import CopyPhotoCore
import CopyPhotoPlatform

@main
struct CopyPhotoApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("CopyPhoto") { ContentView(model: model) }
            .defaultSize(width: 760, height: 560)
    }
}
