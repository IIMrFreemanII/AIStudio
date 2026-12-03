import AIStudioAppCore
import AIStudioSmoke

// AIStudio's entry point: the app lives in AIStudioAppCore, its smoke tests in AIStudioSmoke (so editing either
// rebuilds only that module). The smoke runs are handed to the delegate, then the SwiftUI app starts.
MainActor.assumeIsolated {
    AppDelegate.launchHooks = { SmokeTest.startLaunchHooks() }
    AIStudioApp.main()
}
