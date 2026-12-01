import Foundation
import Testing
@testable import LLMClient

/// What the welcome page's recent generations take from a chat.
struct ChatMadeTests {
    @Test func characterChatsGivePhotosAndVideosNotVoiceNotesOrAttachments() {
        var t = ChatTranscript(title: "Fox", serverID: "s", modelID: "m")
        t.append(ChatTurn(role: .user, text: "hi", images: ["upload.jpg"]))
        var reply = ChatTurn(role: .assistant, text: "here", date: Date(timeIntervalSince1970: 50))
        reply.media = [ChatMedia(kind: "photo", prompt: "p", status: .done, file: "photo.png"),
                       ChatMedia(kind: "voice", prompt: "v", status: .done, file: "voice.wav"),
                       ChatMedia(kind: "video", prompt: "v", status: .done, file: "clip.mp4"),
                       ChatMedia(kind: "photo", prompt: "p", status: .failed),
                       ChatMedia(kind: "photo", prompt: "p", status: .running, file: "half.png")]
        t.append(reply)
        #expect(t.madeFiles == [ChatMadeFile(name: "photo.png", date: Date(timeIntervalSince1970: 50), isVideo: false),
                                ChatMadeFile(name: "clip.mp4", date: Date(timeIntervalSince1970: 50), isVideo: true)])
    }

    @Test func promptChatsGiveDraftsAndOnlyTheClipOfAVideoDraft() {
        var t = ChatTranscript(title: "Prompts", serverID: "s", modelID: "m")
        t.promptChat = true
        t.append(ChatTurn(role: .user, text: "a fox", images: ["ref.jpg"]))
        var image = ChatTurn(role: .tool, text: "Try 1", toolCallID: "a")
        image.images = ["try1.jpg"]
        t.append(image)
        var video = ChatTurn(role: .tool, text: "Try 2", toolCallID: "b")
        video.images = ["frame1.jpg", "frame2.jpg"]
        video.toolFiles = ["prompt-clip-1.mp4"]
        t.append(video)
        #expect(t.madeFiles.map(\.name) == ["try1.jpg", "prompt-clip-1.mp4"])
    }

    @Test func otherChatsMakeNothingEvenWithToolScreenshots() {
        var t = ChatTranscript(title: "Code", serverID: "s", modelID: "m")
        var tool = ChatTurn(role: .tool, text: "shot", toolCallID: "c")
        tool.images = ["screen.jpg"]
        t.append(tool)
        #expect(t.madeFiles.isEmpty)
    }
}
