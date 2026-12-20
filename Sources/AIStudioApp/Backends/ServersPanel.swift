import AppKit
import AIStudioProtocol
import MGDesign
import NodesRemote
import SwiftUI
import ChatKit

/// Rail panel: the servers this app can send work to. The servers are MetalGraphics (`ServersListHost`); with a GPU
/// server saved, a second tab shows its language models (ChatKit's SwiftUI section) until ChatKit moves.
struct ServersRailPanel: View {
    var body: some View {
        if let bridge = ServersBridge.current {
            ServersRailContent(bridge: bridge)
        }
    }
}

private struct ServersRailContent: View {
    @Environment(AppModel.self) private var model
    @Bindable var bridge: ServersBridge

    var body: some View {
        let store = model.connections
        VStack(spacing: 0) {
            if !store.gpuServers.isEmpty {
                MGSegmentedPicker(selection: $bridge.tab,
                                  options: [(ServersTab.servers, "Servers"), (ServersTab.languageModels, "Language Models")])
                    .padding(8)
                    .mgTestAnchor("servers-tabs")
                MGDivider()
            }
            if bridge.tab == .languageModels && !store.gpuServers.isEmpty {
                ScrollView {
                    LLMModelsSection().padding(12)
                }
                .mgScrollIndicators()
            } else {
                ServersListHost()
            }
        }
        .task { if store.checksOnAppear { await store.refreshAll() } }
    }
}

/// Toolbar menu: where the active tab's runs go.
struct RunTargetPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let current = model.active.backendID
        MGMenuButton(kind: .bordered) {
            MGMenuItem.header("Run On")
            MGMenuItem.button("This Mac", icon: "laptopcomputer", checked: current == BackendID.local) {
                model.active.backendID = BackendID.local
            }
            for c in model.connections.macServers {
                MGMenuItem.button(c.name, icon: "server.rack", checked: current == c.id) { model.active.backendID = c.id }
            }
            MGMenuItem.divider
            MGMenuItem.button("Manage Servers…") { model.showServersPanel = true }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: current == BackendID.local ? "laptopcomputer" : "server.rack")
                Text(model.backendName(current)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(MG.secondaryLabel)
            }
        }
        .mgHelp("Where this tab's graphs run")
        .accessibilityLabel("Run on \(model.backendName(current))")
    }
}
