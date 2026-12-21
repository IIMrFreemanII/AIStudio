import AIStudioAppCore
import AIStudioSmokeChecks
import MetalGraphicsSmokeInProcess
import Testing

/// AIStudio's smoke suite in memory: each check on a new copy of the app (`AIStudioShell.automation`: the four scenes
/// headless, the model and its bridges as a launch makes them, nothing started that a launch would start beside the
/// app), through the automation host MCP uses.
@Suite(.serialized) struct SmokeTests {
    @Test(arguments: AIStudioSmoke.suite.checkNames(for: .inProcess))
    func smoke(_ check: String) async {
        await InProcessSmoke.run(check, of: AIStudioSmoke.suite, app: AIStudioShell.automation)
    }
}
