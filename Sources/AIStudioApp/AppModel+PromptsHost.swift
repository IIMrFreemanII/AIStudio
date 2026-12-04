import AIStudioLibrary
import Characters
import Foundation
import GraphRuntime
import LLMClient
import PromptStudio
import NodesRemote

/// The app as the prompt tools' host: GPU servers, the chat models, the Models library and characters, and new tabs.
extension AppModel: PromptsHost {
    package var llmListings: [String: LLMListing] { llm.listings }
    package func llmModel(_ key: LLMKey) -> LLMModel? { llm.model(key) }
    package func llmClient(_ serverID: String) -> LLMServerClient? { llm.client(serverID) }
    package func refreshLLM(_ serverID: String) async { await llm.refresh(serverID) }
    package func refreshAllLLMs() async { await llm.refreshAll() }

    package func openWorkflowTab(_ graph: Graph, name: String) { _ = openTab(graph, name: name) }

    /// Checks the first GPU server unless it's already known to be online (right after launch nothing has checked it),
    /// and waits for a check another screen already started.
    package func checkGPUServer() async {
        guard let id = connections.gpuServers.first?.id else { return }
        if case .gpuOnline? = connections.status[id] { return }
        await connections.test(id)
        for _ in 0..<150 {
            guard case .checking? = connections.status[id] else { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
