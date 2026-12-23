import CEmu88
import CFluidSynth
import CYMFM
import Foundation
import MidiCompat
import Testing

@testable import MidiBackends

// S03 acceptance: vendored C libraries link and report versions.

@Test func fluidSynthVersion() {
    let v = String(cString: fluid_version_str())
    print("FluidSynth:", v)
    #expect(!v.isEmpty)
}

@Test func emu88VersionAndDevices() {
    let version = String(cString: emu88_get_library_version_string())
    print("88emu:", version)
    #expect(!version.isEmpty)
    #expect(emu88_get_device_count() > 0)
    #expect(emu88_get_device_midi_port_count(emu88_device_id(EMU88_DEVICE_SC88)) == 2)
}

@Test func ymfm262NativeRate() {
    // WP3-2b: the sole FM engine is the ymfm YMF262; verify the native
    // library links and reports the facade's integer-divided rate
    // (14,318,180 / 288 = 49,715), matching OPL3PitchEndToEndTests.
    let chip = cymf262_new(14_318_180)!
    defer { cymf262_free(chip) }
    cymf262_reset(chip)
    let rate = cymf262_sample_rate(chip)
    print("YMF262 native rate:", rate)
    #expect(rate == 49_715)
}

@Test func ymfm262BackendSoundsA4AtPitch() {
    // Consumer-level counterpart to ymfm262NativeRate above: through
    // the public Swift backend, A4 on the bundled bank must sound at
    // pitch (440 Hz) after the native-rate resampler.
    let backend = YMF262Backend()
    try! backend.configure(sampleRate: 48_000)
    [
        TimedBackendEvent(
            sampleOffset: 0, port: 0, channel: 0, event: .noteOn(note: 69, velocity: 127))
    ]
    .withUnsafeBufferPointer { backend.send($0) }
    var left = [Float](repeating: 0, count: 24_000)
    var right = [Float](repeating: 0, count: 24_000)
    // E17 contract: render blocks are capped at 4096 frames.
    // Buffer counts are hoisted: touching `left`/`right` themselves
    // inside their own withUnsafeMutableBufferPointer closures is
    // an overlapping access.
    let frameTotal = left.count
    left.withUnsafeMutableBufferPointer { lp in
        right.withUnsafeMutableBufferPointer { rp in
            var done = 0
            while done < frameTotal {
                let n = min(512, frameTotal - done)
                backend.render(
                    left: lp.baseAddress! + done, right: rp.baseAddress! + done, frameCount: n)
                done += n
            }
        }
    }
    // Default-bank piano spectra defeat zero-crossing pitch
    // (strong harmonics double the crossings); pin A4 spectrally.
    func toneAmplitude(_ hz: Double) -> Double {
        var re = 0.0
        var im = 0.0
        for (i, v) in left.enumerated() where i >= 4800 {
            let angle = 2 * Double.pi * hz * Double(i) / 48_000
            re += Double(v) * cos(angle)
            im -= Double(v) * sin(angle)
        }
        return 2 * (re * re + im * im).squareRoot() / Double(left.count - 4800)
    }
    let amp440 = toneAmplitude(440)
    let ampGuard = toneAmplitude(392)
    print("YMF262 A4 amplitude:", amp440)
    #expect(
        amp440 > 0.001 && amp440 > ampGuard * 3,
        "A4 must sound at pitch (440: \(amp440), guard: \(ampGuard))")
}
