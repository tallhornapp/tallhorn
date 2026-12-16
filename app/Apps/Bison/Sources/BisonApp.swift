import BisonFeatures
import BisonUI
import SwiftUI

/// Entry point. Scene wiring only — everything else lives in BisonKit so it can be tested.
@main
struct BisonApp: App {
    @NSApplicationDelegateAdaptor(BisonAppDelegate.self) private var appDelegate
    @State private var environment = AppEnvironment.withAgentUI()

    var body: some Scene {
        BisonScenes(environment: environment)
    }
}
