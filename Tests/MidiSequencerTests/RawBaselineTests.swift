// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

@Suite(.serialized)
struct RawBaselineTests {
    private func capture(
        _ payload: CommitSongPayload, backend: any AudioSynthBackend,
        stage: MixerSettings, blocks: Int, processed: Bool = false
    ) -> [Float] {
        let core = EngineRenderCore(sampleRate: 48_000, output: processed ? .processed : .raw)
        core.loadSongStopped(
            payload.song, backends: [backend], engines: payload.engines,
            tracker: payload.tracker, router: payload.router)
        core.setMixerStopped(stage)
        _ = core.commands.post(.setMixer(MixerSnapshot(stage)), generation: 0, timeout: 5)
        if processed {
            #expect(core.limiterLatencyFrames > 0)
        } else {
            #expect(core.limiterLatencyFrames == 0)
        }
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        var pcm: [Float] = []
        var left = [Float](repeating: 0, count: 512)
        var right = left
        for _ in 0..<blocks {
            let start = pcm.count
            let update = core.render(intoLeft: &left, intoRight: &right, frameCount: 512) { l, r, n in
                for i in 0..<n {
                    pcm.append(l[i])
                    pcm.append(r[i])
                }
            }
            // These fixtures have no pacing mute: compare actual stereo output at unity gain.
            let frames = (pcm.count - start) / 2
            let matches = (0..<frames).allSatisfy { i in
                left[i].bitPattern == pcm[start + 2 * i].bitPattern
                    && right[i].bitPattern == pcm[start + 2 * i + 1].bitPattern
            }
            if processed {
                #expect(!core.mixerFailed)
                #expect(left.allSatisfy { abs($0) <= 1 } && right.allSatisfy { abs($0) <= 1 })
            } else {
                #expect(matches)
            }
            if update?.reachedEnd == true { break }
        }
        return pcm
    }

    private func report(_ name: String, _ pcm: [Float], expected: String? = nil) {
        let hash = pcm.withUnsafeBytes { SHA256.hash(data: $0) }
            .map { String(format: "%02x", $0) }.joined()
        let peak = pcm.lazy.map { abs($0) }.max() ?? 0
        let rms = sqrt(pcm.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(pcm.count))
        print("RAW \(name) frames=\(pcm.count / 2) peak=\(peak) rms=\(rms) sha256=\(hash)")
        // E21 normally uses tolerances across synth/toolchain versions.
        if let expected, ProcessInfo.processInfo.environment["RMP_RAW_STRICT"] == "1" {
            #expect(hash == expected)
        }
    }

    @Test func gsRelease() throws {
        func run(_ stage: MixerSettings, processed: Bool = false) throws -> [Float] {
            let (backend, catalog) = try e21Fluid()
            var song = E21SongBuilder()
            song.addSysEx(tick: 0, port: 0, decoded: .reset(.gs))
            song.addSysEx(tick: 480, port: 0, decoded: .effect(.gsReverbMacro(4)))
            song.addSysEx(tick: 960, port: 0, decoded: .effect(.gsReverbLevel(127)))
            song.addCC(tick: 1200, channel: 0, controller: 91, value: 127)
            song.addPC(tick: 1440, channel: 0, program: 48)
            song.addNote(tick: 2400, channel: 0, key: 60, velocity: 120, lengthTicks: 24000)
            let payload = try song.buildPayload(
                endTick: 28_800, sourceStandards: [.gs], backend: backend, catalog: catalog)
            return capture(payload, backend: backend, stage: stage, blocks: 900, processed: processed)
        }
        let raw = try run(MixerSettings())
        // Native FluidSynth FX; docs/RAW_BASELINE.md retains the pre-migration capture.
        report("GS", raw, expected: "ad37eda098f15ea77956cedc1f838211e4fc6ebeab4d17cea495509c37e7fd9c")
        try #require(raw.count > 2 * 76_800)
        #expect(raw.dropFirst(2 * 76_800).contains { abs($0) > 0.0001 })
        var stage = MixerSettings()
        stage.reverbMix = 0.6
        stage.crossfeed = true
        stage.eqDB[2] = 9
        let rawWithSettings = try run(stage)
        #expect(rawWithSettings == raw)
        let processedSource = try run(stage, processed: true)
        #expect(processedSource == raw)
    }

    @Test func type2Overload() throws {
        let tone = TestToneBackend()
        tone.amplitude = 1.5
        let cut = 20_137
        let (payload, _) = try type2Payload(firstEnd: UInt32(cut), tone: tone)
        let raw = capture(payload, backend: tone, stage: MixerSettings(), blocks: 80)
        report("Type2", raw, expected: "7b3ed0974a54623ef6c4966910eef47bb2abff4e492035fe733403551aad1226")
        try #require(raw.count == 2 * 512 * 80)
        #expect(raw.contains { abs($0) > 1 })
        #expect(raw[2 * (cut - 1)] != 0)
        #expect(raw[2 * cut] == 0)
        #expect(raw[2 * (cut + 1)] != 0)
    }
}
