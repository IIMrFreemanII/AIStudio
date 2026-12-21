import AppKit
import GraphRuntime
import ImageIO
import AIStudioLibrary
import MGDesign
import MLXDiffusionCore
import MovieStudio
import Foundation
import UniformTypeIdentifiers
import Objects3D
import Viewer3D
import ChatKit
import NodesRemote

/// The panels the icon rail switches between.
package enum SidebarPanel: String, CaseIterable, Identifiable {
    case workflows, movies, objects, chats, presets, assets, queue, nodes, servers
    /// Drawn by MetalGraphics; only while `MetalGraphicsPreview.isEnabled`.
    case metalGraphics = "metalgraphics"
    package var id: String { rawValue }

    /// The panels the rail shows: the MetalGraphics preview only when it is on.
    package static var visible: [SidebarPanel] {
        allCases.filter { $0 != .metalGraphics || MetalGraphicsPreview.isEnabled }
    }

    package var title: String {
        switch self {
        case .workflows: return "Workflows"
        case .movies: return "Movies"
        case .objects: return "3D Objects"
        case .chats: return "Sessions"
        case .presets: return "Presets"
        case .assets: return "Assets"
        case .queue: return "Queue"
        case .nodes: return "Node Library"
        case .servers: return "Servers"
        case .metalGraphics: return "MetalGraphics Preview"
        }
    }

    /// The rail's caption under the icon (short enough for its width).
    var caption: String { self == .nodes ? "Nodes" : self == .objects ? "3D" : self == .metalGraphics ? "MG" : title }

    var symbol: String {
        switch self {
        case .workflows: return "folder"
        case .movies: return "film.stack"
        case .objects: return "cube"
        case .chats: return "bubble.left.and.bubble.right"
        case .presets: return "square.grid.2x2"
        case .assets: return "photo.stack"
        case .queue: return "list.bullet.rectangle"
        case .nodes: return "point.3.connected.trianglepath.dotted"
        case .servers: return "server.rack"
        case .metalGraphics: return "sparkles.rectangle.stack"
        }
    }
}

// MARK: - workflows

// The Workflows panel is MetalGraphics: `WorkflowsPanel` in MGSurfaces, kept in step by `WorkflowsBridge`.

// MARK: - node library

// The Node Library is MetalGraphics: `NodeLibraryPanel` in MGSurfaces, kept in step by `NodeLibraryBridge`.

/// A node the library asked the editor to add (at the view centre, or where it was dropped).
package struct NodeAddRequest: Equatable {
    /// What a Node Library row's drag carries: `NodeLibraryStore.dragPrefix`, which the smoke check holds it to.
    package static let dragPrefix = "aistudio-node:"
    let id = UUID()
    package let type: String
}

// MARK: - assets

// The Assets panel is MetalGraphics: `AssetsPanel` in MGSurfaces, kept in step by `AssetsBridge`.
