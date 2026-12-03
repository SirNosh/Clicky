import SwiftUI

@main
struct ClickyApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            CameraScreen()
                .environment(model)
                .preferredColorScheme(.dark)
                .statusBarHidden()
        }
    }
}
