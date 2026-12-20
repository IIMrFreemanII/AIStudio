import AIStudioLibrary
import AppKit
import ChatKit
import MGDesign
import MovieStudio
import Objects3D
import Object3DChats
import SwiftUI

// The SwiftUI the main window's MetalGraphics tree (`MainWindow`) hosts until it moves (docs/
// metalgraphics-migration-plan.md, phase 4.7): what is in front instead of the workflow, the Graph Helper, and the
// SwiftUI sidebar panels. This file imports SwiftUI only.

/// What is in front instead of the workflow: the welcome page, a movie, a 3D object, or a chat (the chat in front and
/// the last few used stay built, hidden: going back to one shows it at once).
struct MainCentre: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.welcomeInFront {
                WelcomeView()
            } else if let movie = model.activeMovie {
                MovieView(doc: movie).id(movie.id)
            } else if let object = model.activeObject {
                Object3DView(doc: object).id(object.id)
            } else if model.activeChat != nil {
                ZStack {
                    ForEach(model.keptChats) { chat in
                        let on = chat.id == model.activeChatID
                        ChatView(doc: chat, inFront: on)
                            .opacity(on ? 1 : 0)
                            .allowsHitTesting(on)
                            .disabled(!on)
                            .accessibilityHidden(!on)
                            .zIndex(on ? 1 : 0)
                    }
                }
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MG.windowBackground)
    }
}

/// The column beside the canvas: the prompt dock of this workflow, else the Graph Helper.
struct MainHelper: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let dock = model.promptDock, dock.workflowID == model.activeTabID {
                PromptDockPanel(doc: dock)
            } else {
                HelperPanel(doc: model.active).id(model.activeTabID)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The sidebar's SwiftUI panels: Movies, 3D Objects, Sessions and Servers.
struct MainSidebarPanel: View {
    @AppStorage("sidebarPanel", store: AppDefaults.shared) private var panelRaw = SidebarPanel.workflows.rawValue

    var body: some View {
        Group {
            switch SidebarPanel(rawValue: panelRaw) ?? .workflows {
            case .movies: MoviesPanel()
            case .objects: Objects3DPanel()
            case .chats: SessionsPanel()
            case .servers: ServersRailPanel()
            default: Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// A 3D result in the results pane: the SwiftUI viewer over the front tab's shown model.
struct MainResult3D: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let doc = model.active
        Group {
            if doc.previewImage == nil, let url = doc.displayedMediaURL, doc.displayedMediaKind == .model3d {
                MediaCanvas(url: url, kind: .model3d).id(url)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A 3D result in the viewer: the SwiftUI viewer over it.
struct MainViewer3D: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let r = model.viewerResult, r.kind == .model3d, let url = r.url {
                MediaCanvas(url: url, kind: .model3d).id(url)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
enum MainWindowHosting {
    /// The three hosting views, with the app's environment. Their sheets and alerts go to the window's presenter,
    /// which ContentView draws over the whole window.
    static func views(model: AppModel, store: ModelStore) -> (centre: NSView, helper: NSView, sidebar: NSView, result3D: NSView, viewer3D: NSView) {
        func host<V: View>(_ view: V) -> NSView {
            NSHostingView(rootView: view
                .environment(model).environment(store).environment(model.presenter)
                .defaultAppStorage(MetalGraphicsPreview.appStorage)
                .mgRoot())
        }
        return (host(MainCentre()), host(MainHelper()), host(MainSidebarPanel()), host(MainResult3D()), host(MainViewer3D()))
    }
}

// The Studio agent's port is ChatKit's, a SwiftUI module: the MetalGraphics bridge reaches it through these.
extension AppModel {
    var studioAgentWorking: Bool { studio.isWorking }
    func toggleStudioAgentPanel() { studio.toggle() }
}
