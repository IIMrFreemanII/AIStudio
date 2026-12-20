import AppKit
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// Add from Link and Add LoRA File, headless: Return in the link field looks it up, Cancel and Add ask main, a
/// target's switch is the target's, and the sheet light and dark: a link found, and a file.
@MainActor
final class LibraryAddPanelTests: XCTestCase {
    private func store(file: Bool) -> LibraryAddStore {
        let store = LibraryAddStore()
        let m = store.model
        m.families = [LibraryFamily(id: "", title: "None"), LibraryFamily(id: "flux.1", title: "FLUX.1"),
                      LibraryFamily(id: "sdxl", title: "SDXL")]
        m.family = "flux.1"
        m.familyTitle = "FLUX.1"
        m.showDetails = true
        m.canAdd = true
        let mac = LibraryTarget(id: "mac")
        mac.name = "This Mac"
        mac.on = true
        let gpu = LibraryTarget(id: "gpu")
        gpu.name = "Cloud GPU"
        if file {
            m.title = "Add LoRA File"
            m.isFile = true
            m.fileName = "fox-style.safetensors"
            m.fileSize = "151 MB"
            m.name = "fox-style"
            mac.enabled = false
            mac.note = "already downloaded"
            mac.tone = "ok"
            gpu.note = "uploaded from this Mac"
        } else {
            m.link = "https://civitai.com/models/12345"
            m.lookup = "found"
            m.cardTitle = "Fox Style · v2"
            m.cardDetail = "LoRA · fox-style-v2.safetensors · 151 MB · Civitai"
            m.cardBase = "For Flux.1 D"
            m.cardTrigger = "Trigger: foxstyle, ink"
            m.name = "Fox Style"
            mac.note = "needs your Civitai API key (Models window)"
            mac.tone = "warning"
            gpu.on = true
            gpu.note = "can download"
            gpu.tone = "ok"
        }
        store.setTargets([mac, gpu])
        return store
    }

    func testReturnInTheLinkFieldLooksItUp() {
        let store = self.store(file: false)
        store.model.lookup = "idle"
        store.model.showDetails = false
        var asked: [LibraryAddAction] = []
        let done = expectation(description: "asked")
        store.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        let h = UIHarness(size: float2(520, 360)) { LibraryAddPanel(store: store) }
        h.settle()
        // The link field: under the title, past the sheet's 20-point padding.
        let title = h.all(Text.self).first { $0.mounted && $0.text == "Add from Link" }
        h.click(at: float2(120, (title.map { $0.position.y + $0.size.y } ?? 40) + 14 + 11))
        h.press(.return)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.lookUp])
    }

    func testCancelAsksMain() throws {
        let store = self.store(file: true)
        var asked: [LibraryAddAction] = []
        let done = expectation(description: "asked")
        store.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        let h = UIHarness(size: float2(520, 420)) { LibraryAddPanel(store: store) }
        h.settle()
        let cancel = try XCTUnwrap(h.all(Text.self).first { $0.mounted && $0.text == "Cancel" })
        h.click(at: cancel.position + cancel.size * 0.5)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.cancel])
    }

    func testItLooksAsRecorded() {
        for (name, file) in [("library-add-link", false), ("library-add-file", true)] {
            let store = self.store(file: file)
            let h = UIHarness(size: float2(520, 460)) { LibraryAddPanel(store: store) }
            defer { h.context.setTheme(.light) }
            for theme in [("light", Theme.light), ("dark", Theme.dark)] {
                h.context.setTheme(theme.1)
                h.settle()
                assertSnapshot(h.snapshot(), named: "\(name)-\(theme.0)", testCase: self)
            }
        }
    }
}
