import AIStudioAppCore
import AIStudioSmoke
import StudioAgent

/// AIStudio's entry point: the app lives in AIStudioAppCore (`AIStudioShell`, on MetalGraphics'
/// `RetainedApplication.run`), the Studio agent above it in StudioAgent (the app reaches it through
/// `StudioAgentPort`), its smoke tests in AIStudioSmoke (so editing any of them rebuilds only that module). The agent
/// factory and the smoke runs are handed to the app, then it runs.
@main
enum AIStudioMain {
    @MainActor static func main() {
        AppModel.makeStudioAgent = { StudioController.make(for: $0) }
        AIStudioAutomation.extraCommands = StudioAutomation.commands
        SmokeTest.prepareBeforeLaunch()
        AIStudioShell.launchHooks = { SmokeTest.startLaunchHooks() }
        AIStudioShell.run()
    }
}
