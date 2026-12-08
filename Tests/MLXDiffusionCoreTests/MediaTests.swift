import CoreGraphics
import Foundation
import MLX
import Testing
@testable import MLXDiffusionCore

func tempURL(_ ext: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
}

@Test func mixPadsResamplesAndOffsets() {
    let a = MediaOps.tone(frequency: 440, seconds: 1, sampleRate: 48000, channels: 2)
    let b = MediaOps.tone(frequency: 220, seconds: 0.5, sampleRate: 24000, channels: 1)
    let m = MediaOps.mix(a, b, gain: 0.5, offset: 0.75)
    #expect(m.sampleRate == 48000)
    #expect(m.channels == 2)
    #expect(m.frameCount == 48000 + 12000)  // b ends 0.75 + 0.5 = 1.25 s in
    #expect(m.samples.max().item(Float.self) <= 1)
    // Before the offset the mix is exactly a.
    #expect(abs(m.samples[0..., ..<30000] - a.samples[0..., ..<30000]).max().item(Float.self) < 1e-6)
}

@Test func fitTrimsAndPads() {
    let t = MediaOps.tone(frequency: 300, seconds: 2, sampleRate: 16000, channels: 1)
    #expect(MediaOps.fit(t, seconds: 1).frameCount == 16000)
    let padded = MediaOps.fit(t, seconds: 3, offset: 0.5)
    #expect(padded.frameCount == 48000)
    #expect(abs(padded.samples[0..., ..<8000]).max().item(Float.self) == 0)
}

@Test func resampleKeepsDuration() {
    let t = MediaOps.tone(frequency: 300, seconds: 1, sampleRate: 22050, channels: 2)
    let r = MediaOps.resample(t, to: 44100)
    #expect(r.frameCount == 44100)
    #expect(abs(r.duration - 1) < 1e-3)
}

@Test func wavRoundTripKeepsSamplesAndMetadata() async throws {
    let url = tempURL("wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let t = MediaOps.tone(frequency: 440, seconds: 0.5, sampleRate: 24000, channels: 2)
    try await MediaIO.writeAudio(t, to: url, format: .wav, metadata: ["aistudio.graph": "{\"nodes\":[]}"])
    let back = try await MediaIO.readAudio(url)
    #expect(back.sampleRate == 24000)
    #expect(back.channels == 2)
    #expect(back.frameCount == t.frameCount)
    #expect(abs(back.samples - t.samples).max().item(Float.self) < 1.0 / 16000)
    #expect(await MediaIO.readMetadata(url)["aistudio.graph"] == "{\"nodes\":[]}")
}

@Test func m4aRoundTripKeepsDurationAndMetadata() async throws {
    let url = tempURL("m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let t = MediaOps.tone(frequency: 440, seconds: 1, sampleRate: 44100, channels: 2)
    try await MediaIO.writeAudio(t, to: url, format: .m4a, metadata: ["k": "v"])
    let back = try await MediaIO.readAudio(url)
    #expect(back.sampleRate == 44100)
    #expect(abs(back.duration - 1) < 0.1)
    #expect(await MediaIO.readMetadata(url) == ["k": "v"])
}

@Test func videoRoundTripWithSoundtrackAndMetadata() async throws {
    let url = tempURL("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    let clip = MediaOps.testPattern(width: 96, height: 64, frames: 24, fps: 12)
    let tone = MediaOps.tone(frequency: 330, seconds: 3, sampleRate: 48000)  // longer than the 2 s video
    try await MediaIO.writeVideo(clip, audio: tone, to: url, metadata: ["aistudio.graph": "{}"])
    let back = try await MediaIO.readVideo(url)
    #expect(back.frameCount == 24)
    #expect(back.width == 96 && back.height == 64)
    #expect(abs(back.fps - 12) < 0.01)
    // Lossy, but colours survive roughly.
    #expect(abs(back.frames - clip.frames).mean().item(Float.self) < 0.06)
    let audio = try #require(back.audio)
    #expect(abs(audio.duration - 2) < 0.1)  // trimmed to the video
    #expect(await MediaIO.readMetadata(url)["aistudio.graph"] == "{}")
    #expect(await MediaIO.posterFrame(url) != nil)
}

/// A 10 s 832×480 clip at 25 fps (252 frames), the size of a character's talking video. Reading it used to take
/// ≈ 30 s in Debug (a per-frame exact `reserveCapacity` copied the whole buffer every frame).
@Test func readingALongClipIsQuick() async throws {
    let url = tempURL("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    let clip = MediaOps.testPattern(width: 832, height: 480, frames: 252, fps: 25)
    try await MediaIO.writeVideo(clip, to: url)
    let start = Date()
    let back = try await MediaIO.readVideo(url)
    let seconds = Date().timeIntervalSince(start)
    print("readVideo 252 × 832×480: \(String(format: "%.2f", seconds)) s")
    #expect(back.frameCount == 252 && back.width == 832 && back.height == 480)
    #expect(abs(back.frames - clip.frames).mean().item(Float.self) < 0.06)
    #expect(seconds < 10, "read in \(seconds) s")
}

@Test func waveformPeaks() {
    let t = MediaOps.tone(frequency: 100, seconds: 1, sampleRate: 8000, channels: 1, amplitude: 0.5)
    let w = MediaIO.waveform(t, buckets: 20)
    #expect(w.count == 20)
    #expect(w.max()! <= 0.5001 && w[10] > 0.45)
}

@Test func remuxKeepsTheEncodingAndAddsMetadata() async throws {
    let source = tempURL("mp4"), copy = tempURL("mp4")
    defer { for u in [source, copy] { try? FileManager.default.removeItem(at: u) } }
    let clip = MediaOps.testPattern(width: 96, height: 64, frames: 12, fps: 16)
    try await MediaIO.writeVideo(clip, to: source)
    try await MediaIO.remuxVideo(source, to: copy, metadata: ["aistudio.graph": "{\"remote\":1}"])
    // The same compressed samples decode to exactly the same frames (an encode would differ).
    let a = try await MediaIO.readVideo(source), b = try await MediaIO.readVideo(copy)
    #expect(a.frameCount == b.frameCount && abs(a.fps - b.fps) < 0.01)
    #expect(abs(a.frames - b.frames).max().item(Float.self) == 0)
    #expect(await MediaIO.readMetadata(copy)["aistudio.graph"] == "{\"remote\":1}")
}

@Test func changingAClipForgetsItsSourceFile() {
    let url = URL(fileURLWithPath: "/tmp/x.mp4")
    var clip = VideoClip(frames: MLXArray.zeros([2, 4, 4, 3]), fps: 16, sourceURL: url)
    #expect(clip.sourceURL == url)
    let copy = clip
    clip.audio = MediaOps.tone(frequency: 440, seconds: 0.1, sampleRate: 8000)
    #expect(clip.sourceURL == nil && copy.sourceURL == url)
    var other = copy
    other.frames = other.frames * 0.5
    #expect(other.sourceURL == nil)
}

@Test func phoneClipsTurnUpright() {
    // A 3×2 frame (width 3, height 2) with each pixel's red value its index: 0 1 2 / 3 4 5.
    let frame: [Float] = (0..<6).flatMap { [Float($0), 0, 0] }
    let (cw, w, h) = MediaIO.rotate(frame, count: 1, width: 3, height: 2, quarterTurns: 1)
    #expect(w == 2 && h == 3)
    #expect(stride(from: 0, to: cw.count, by: 3).map { Int(cw[$0]) } == [3, 0, 4, 1, 5, 2])  // 90° clockwise
    let (ccw, _, _) = MediaIO.rotate(frame, count: 1, width: 3, height: 2, quarterTurns: 3)
    #expect(stride(from: 0, to: ccw.count, by: 3).map { Int(ccw[$0]) } == [2, 5, 1, 4, 0, 3])
    let (flip, _, _) = MediaIO.rotate(frame, count: 1, width: 3, height: 2, quarterTurns: 2)
    #expect(stride(from: 0, to: flip.count, by: 3).map { Int(flip[$0]) } == [5, 4, 3, 2, 1, 0])
    #expect(MediaIO.quarterTurns(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)) == 1)  // a phone's portrait
    #expect(MediaIO.quarterTurns(.identity) == 0)
    #expect(MediaIO.quarterTurns(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)) == 3)
}

@Test func soundtracksBelow44kAreEncodedAt48k() async throws {
    #expect(MediaIO.aacRate(44100) == 44100 && MediaIO.aacRate(48000) == 48000)
    #expect([8000, 11025, 16000, 22050, 24000, 32000, 96000].allSatisfy { MediaIO.aacRate($0) == 48000 })
    // A lip-sync model's 16 kHz mono and a 22.05 kHz stereo track: AAC refused both at our bitrates before.
    for (rate, channels) in [(16000, 1), (22050, 2)] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aac-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let clip = VideoClip(frames: MLXArray.zeros([24, 64, 64, 3]), fps: 24,
                             audio: MediaOps.tone(frequency: 300, seconds: 1, sampleRate: rate, channels: channels))
        try await MediaIO.writeVideo(clip, to: url)
        let back = try await MediaIO.readVideo(url)
        #expect(back.audio?.sampleRate == 48000 && back.frameCount == 24)
        let m4a = FileManager.default.temporaryDirectory.appendingPathComponent("aac-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: m4a) }
        try await MediaIO.writeAudio(clip.audio!, to: m4a, format: .m4a)
        #expect(try await MediaIO.readAudio(m4a).sampleRate == 48000)
    }
}
