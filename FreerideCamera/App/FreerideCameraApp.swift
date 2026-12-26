import SwiftUI

@main
struct FreerideCameraApp: App {
    @State private var model = CameraModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            CameraScreen(model: model)
                .preferredColorScheme(.dark)
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
        }
        .onChange(of: phase, initial: true) { _, phase in
            switch phase {
            case .active: model.appear()
            case .background: model.disappear()
            default: break
            }
        }
    }
}
