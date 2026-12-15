import CoreAudio
import CoreGraphics
@testable import SoftVolume
import SoftVolumeDSP
import XCTest

final class VolumeCurveTests: XCTestCase {
    func testEndsAndMonotonic() {
        XCTAssertEqual(VolumeCurve.gain(for: 0), 0)
        XCTAssertEqual(VolumeCurve.gain(for: 1), 1, accuracy: 1e-6)
        var last: Float = -1
        for i in 0...64 {
            let g = VolumeCurve.gain(for: Double(i) / 64)
            XCTAssertGreaterThan(g, last)
            last = g
        }
    }

    func testPerceptual() {
        // Half way is -25 dB (about 5.6% amplitude), not 50%.
        XCTAssertEqual(Double(VolumeCurve.gain(for: 0.5)), pow(10, -25.0 / 20), accuracy: 1e-6)
        XCTAssertEqual(Double(VolumeCurve.gain(for: 1.0 / 16)), pow(10, -50.0 * 15 / 16 / 20), accuracy: 1e-6)
    }

    func testStepsSnapToGrid() {
        XCTAssertEqual(VolumeCurve.step(0.5, up: true, fine: false), 9.0 / 16)
        XCTAssertEqual(VolumeCurve.step(0.5, up: false, fine: false), 7.0 / 16)
        XCTAssertEqual(VolumeCurve.step(0.30, up: true, fine: false), 5.0 / 16)
        XCTAssertEqual(VolumeCurve.step(0.30, up: false, fine: false), 4.0 / 16)
        XCTAssertEqual(VolumeCurve.step(0.5, up: true, fine: true), 33.0 / 64)
        XCTAssertEqual(VolumeCurve.step(1, up: true, fine: false), 1)
        XCTAssertEqual(VolumeCurve.step(0, up: false, fine: false), 0)
    }

    func testSixteenPressesFromSilenceReachFull() {
        var level = 0.0
        for _ in 0..<16 { level = VolumeCurve.step(level, up: true, fine: false) }
        XCTAssertEqual(level, 1)
    }
}

final class VolumeStateTests: XCTestCase {
    func testMuteTogglesBackToLevel() {
        var s = VolumeState(level: 0.75)
        s.toggleMute()
        XCTAssertTrue(s.muted)
        XCTAssertEqual(s.gain, 0)
        s.toggleMute()
        XCTAssertFalse(s.muted)
        XCTAssertEqual(s.level, 0.75)
    }

    func testStepUnmutes() {
        var s = VolumeState(level: 0.5, muted: true)
        s.step(up: true, fine: false)
        XCTAssertFalse(s.muted)
        XCTAssertEqual(s.level, 9.0 / 16)
    }

    func testMuteAtZeroRestoresLastAudible() {
        var s = VolumeState(level: 2.0 / 16)
        s.step(up: false, fine: false)
        s.step(up: false, fine: false)
        XCTAssertEqual(s.level, 0)
        s.toggleMute()
        XCTAssertEqual(s.level, 1.0 / 16)
        XCTAssertFalse(s.muted)
    }
}

final class MediaKeyParseTests: XCTestCase {
    private func data1(code: Int, down: Bool, repeat r: Bool = false) -> Int {
        (code << 16) | ((down ? 0x0A : 0x0B) << 8) | (r ? 1 : 0)
    }

    func testVolumeKeys() {
        let up = MediaKeyInterceptor.parse(subtype: 8, data1: data1(code: 0, down: true), flags: [])
        XCTAssertEqual(up?.key, .volumeUp)
        XCTAssertEqual(up?.isDown, true)
        XCTAssertEqual(MediaKeyInterceptor.parse(subtype: 8, data1: data1(code: 1, down: false), flags: [])?.key, .volumeDown)
        let mute = MediaKeyInterceptor.parse(subtype: 8, data1: data1(code: 7, down: true, repeat: true), flags: [.maskShift, .maskAlternate])
        XCTAssertEqual(mute?.key, .mute)
        XCTAssertEqual(mute?.isRepeat, true)
        XCTAssertEqual(mute?.shift, true)
        XCTAssertEqual(mute?.option, true)
    }

    func testIgnoresOtherKeys() {
        XCTAssertNil(MediaKeyInterceptor.parse(subtype: 8, data1: data1(code: 16, down: true), flags: []))   // play
        XCTAssertNil(MediaKeyInterceptor.parse(subtype: 8, data1: data1(code: 2, down: true), flags: []))    // brightness
        XCTAssertNil(MediaKeyInterceptor.parse(subtype: 7, data1: data1(code: 0, down: true), flags: []))
    }
}

final class RenderTests: XCTestCase {
    /// Runs one cycle on interleaved stereo in/out buffers.
    private func render(_ state: OpaquePointer, input: [Float], inChannels: UInt32 = 2, outChannels: UInt32 = 2,
                        frames: Int) -> [Float] {
        var inData = input
        var outData = [Float](repeating: .nan, count: frames * Int(outChannels))
        inData.withUnsafeMutableBytes { inRaw in
            outData.withUnsafeMutableBytes { outRaw in
                var inList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: inChannels, mDataByteSize: UInt32(inRaw.count), mData: inRaw.baseAddress))
                var outList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: outChannels, mDataByteSize: UInt32(outRaw.count), mData: outRaw.baseAddress))
                SVRenderStateProcess(state, &inList, &outList)
            }
        }
        return outData
    }

    func testUnityCopiesAndZeroSilences() {
        let s = SVRenderStateCreate()
        defer { SVRenderStateDestroy(s) }
        SVRenderStateConfigure(s, 48_000, 0.015)
        let input: [Float] = [0.5, -0.5, 0.25, -0.25]
        XCTAssertEqual(render(s, input: input, frames: 2), input)
        SVRenderStateSetTargetGain(s, 0)
        SVRenderStateSnapToTarget(s)
        XCTAssertEqual(render(s, input: input, frames: 2), [0, 0, 0, 0])
    }

    func testGlideHasNoJump() {
        let s = SVRenderStateCreate()
        defer { SVRenderStateDestroy(s) }
        SVRenderStateConfigure(s, 48_000, 0.015)
        SVRenderStateSetLimiter(s, 0, 1)   // full-scale input: measure the glide alone
        SVRenderStateSetTargetGain(s, 0)
        let frames = 4800   // 100 ms
        let out = render(s, input: [Float](repeating: 1, count: frames * 2), frames: frames)
        // Starts near 1, falls smoothly, every step small, ends near 0.
        XCTAssertGreaterThan(out[0], 0.99)
        for f in 1..<frames { XCTAssertLessThan(abs(out[f * 2] - out[(f - 1) * 2]), 0.002) }
        XCTAssertLessThan(out[(frames - 1) * 2], 0.01)
    }

    func testLimiterNeverExceedsCeiling() {
        let s = SVRenderStateCreate()
        defer { SVRenderStateDestroy(s) }
        SVRenderStateConfigure(s, 48_000, 0.015)
        SVRenderStateSetLimiter(s, 1, 0.5)
        // A mix that clips (peaks at 1.6): a 1 kHz sine, 10 ms.
        let frames = 480
        var input = [Float]()
        for f in 0..<frames { let v = Float(1.6 * sin(2 * Double.pi * 1000 * Double(f) / 48_000)); input += [v, v] }
        let out = render(s, input: input, frames: frames)
        XCTAssertLessThan(out.map(abs).max()!, 0.5 + 1e-6)
        let d = SVRenderStateTakeDiagnostics(s)
        XCTAssertGreaterThan(d.inputPeak, 1.5)
        XCTAssertGreaterThan(d.clippedInput, 0)
        XCTAssertLessThan(d.minLimiterGain, 0.35)
        // Diagnostics reset after reading.
        XCTAssertEqual(SVRenderStateTakeDiagnostics(s).inputPeak, 0)
    }

    func testLimiterLeavesQuietAudioAlone() {
        let s = SVRenderStateCreate()
        defer { SVRenderStateDestroy(s) }
        let input: [Float] = [0.3, -0.3, 0.2, -0.2]
        XCTAssertEqual(render(s, input: input, frames: 2), input)
    }

    func testBassCutRemovesLowsKeepsHighs() {
        func rms(hz: Double, cut: Float) -> Float {
            let s = SVRenderStateCreate()
            defer { SVRenderStateDestroy(s) }
            SVRenderStateConfigure(s, 48_000, 0.015)
            SVRenderStateSetLimiter(s, 0, 1)
            SVRenderStateSetHighpass(s, cut)
            let frames = 48_000 / 2
            var input = [Float]()
            for f in 0..<frames { let v = Float(0.5 * sin(2 * Double.pi * hz * Double(f) / 48_000)); input += [v, v] }
            let out = render(s, input: input, frames: frames)
            let tail = out.suffix(out.count / 2)   // skip the filter's settling
            return (tail.reduce(0) { $0 + $1 * $1 } / Float(tail.count)).squareRoot()
        }
        let flat = rms(hz: 40, cut: 0)
        XCTAssertLessThan(rms(hz: 40, cut: 120), flat * 0.15)         // 40 Hz under a 120 Hz cut: about -19 dB
        XCTAssertEqual(rms(hz: 2000, cut: 120), rms(hz: 2000, cut: 0), accuracy: 0.01)
    }

    func testMidCutHitsOnlyTheMids() {
        func level(hz: Double, midDB: Float) -> Double {
            let s = SVRenderStateCreate()
            defer { SVRenderStateDestroy(s) }
            SVRenderStateConfigure(s, 48_000, 0.015)
            SVRenderStateSetLimiter(s, 0, 1)
            SVRenderStateSetTone(s, 0, midDB, 0, 1000)
            let frames = 24_000
            var input = [Float]()
            for f in 0..<frames { let v = Float(0.25 * sin(2 * Double.pi * hz * Double(f) / 48_000)); input += [v, v] }
            let tail = render(s, input: input, frames: frames).suffix(frames)
            return 20 * log10(Double((tail.reduce(0) { $0 + $1 * $1 } / Float(tail.count)).squareRoot()))
        }
        XCTAssertEqual(level(hz: 1000, midDB: -6) - level(hz: 1000, midDB: 0), -6, accuracy: 0.2)
        XCTAssertEqual(level(hz: 100, midDB: -6) - level(hz: 100, midDB: 0), 0, accuracy: 1.0)
        XCTAssertEqual(level(hz: 10_000, midDB: -6) - level(hz: 10_000, midDB: 0), 0, accuracy: 1.0)
    }

    func testMonoFeedsBothSidesAndExtraChannelsAreSilent() {
        let s = SVRenderStateCreate()
        defer { SVRenderStateDestroy(s) }
        let out = render(s, input: [0.5, 0.25], inChannels: 1, outChannels: 4, frames: 2)
        XCTAssertEqual(out, [0.5, 0.5, 0, 0, 0.25, 0.25, 0, 0])
    }

    func testInputOffsetSkipsDeviceInputs() {
        let s = SVRenderStateCreate()
        defer { SVRenderStateDestroy(s) }
        SVRenderStateSetInputBufferOffset(s, 1)
        // Two input buffers: [device mic (ignored), tap]. AudioBufferList with 2 buffers needs manual layout.
        var mic: [Float] = [9, 9]
        var tap: [Float] = [0.1, 0.2]
        var out = [Float](repeating: .nan, count: 2)
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        mic.withUnsafeMutableBytes { m in
            tap.withUnsafeMutableBytes { t in
                out.withUnsafeMutableBytes { o in
                    list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(m.count), mData: m.baseAddress)
                    list[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(t.count), mData: t.baseAddress)
                    var outList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(o.count), mData: o.baseAddress))
                    SVRenderStateProcess(s, list.unsafePointer, &outList)
                }
            }
        }
        XCTAssertEqual(out, [0.1, 0.2])
    }
}

final class MultiOutputTests: XCTestCase {
    private let composition: [String: Any] = [
        "master": "speaker", "stacked": 1,
        "subdevices": [["uid": "speaker", "drift": 0, "drift quality": 127], ["uid": "hdmi", "drift": 1]],
    ]

    func testGroupKeepsClockDriftAndOrder() {
        let g = AudioDeviceGroup(composition: composition, available: ["hdmi": (id: 2, outputStreams: 1), "speaker": (id: 1, outputStreams: 1)])
        XCTAssertEqual(g?.members.map(\.uid), ["speaker", "hdmi"])
        XCTAssertEqual(g?.members.map(\.driftCompensation), [false, true])
        XCTAssertEqual(g?.mainUID, "speaker")
        XCTAssertEqual(g?.mirrored, true)
    }

    func testMissingClockFallsBackToTheRemainingDevice() {
        let g = AudioDeviceGroup(composition: composition, available: ["hdmi": (id: 2, outputStreams: 1)])
        XCTAssertEqual(g?.mainUID, "hdmi")
        XCTAssertEqual(g?.members.map(\.driftCompensation), [false])
        XCTAssertNil(AudioDeviceGroup(composition: composition, available: [:]))
    }

    /// Stereo in, two stereo devices out: both get left/right, with the gain applied once.
    private func renderTwoDevices(mirrored: Bool) -> ([Float], [Float]) {
        let s = SVRenderStateCreate()
        defer { SVRenderStateDestroy(s) }
        SVRenderStateConfigure(s, 48_000, 0.015)
        SVRenderStateSetTargetGain(s, 0.5)
        SVRenderStateSnapToTarget(s)
        let groups: [UInt32] = mirrored ? [1, 1] : []
        _ = SVRenderStateSetMirrorGroups(s, groups, UInt32(groups.count))
        var input: [Float] = [0.4, -0.2], a: [Float] = [9, 9], b: [Float] = [9, 9]
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        input.withUnsafeMutableBytes { i in
            a.withUnsafeMutableBytes { x in
                b.withUnsafeMutableBytes { y in
                    list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 8, mData: x.baseAddress)
                    list[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 8, mData: y.baseAddress)
                    var inList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: 8, mData: i.baseAddress))
                    SVRenderStateProcess(s, &inList, list.unsafeMutablePointer)
                }
            }
        }
        return (a, b)
    }

    func testEveryMirroredDeviceGetsTheAudio() {
        let (a, b) = renderTwoDevices(mirrored: true)
        XCTAssertEqual(a, [0.2, -0.1])
        XCTAssertEqual(b, [0.2, -0.1])
    }

    func testUnmirroredChannelsRunOn() {
        let (a, b) = renderTwoDevices(mirrored: false)
        XCTAssertEqual(a, [0.2, -0.1])
        XCTAssertEqual(b, [0, 0])
    }
}

final class WatchdogTests: XCTestCase {
    func testReleasesWhenAppsPlayIntoASilentTap() {
        var w = SoftVolumeWatchdog()
        let actions = (1...4).map { w.tick(cycles: UInt64($0), heardAudio: false, someonePlaying: true) }
        XCTAssertEqual(actions, [.none, .none, .none, .release])
    }

    func testRealSilenceIsFine() {
        var w = SoftVolumeWatchdog()
        for i in 1...20 { XCTAssertEqual(w.tick(cycles: UInt64(i), heardAudio: true, someonePlaying: true), .none) }
        for i in 21...40 { XCTAssertEqual(w.tick(cycles: UInt64(i), heardAudio: false, someonePlaying: false), .none) }
    }

    func testRebuildsWhenTheCallbackStalls() {
        var w = SoftVolumeWatchdog()
        XCTAssertEqual((0..<3).map { _ in w.tick(cycles: 7, heardAudio: true, someonePlaying: false) }, [.none, .none, .rebuild])
    }
}

final class DeviceQueryTests: XCTestCase {
    /// Read-only sanity check against the real machine: the default output can be described.
    func testDefaultOutputDescribes() throws {
        guard let id = CoreAudioQuery.defaultOutputDevice() else { throw XCTSkip("no output device") }
        let d = try XCTUnwrap(CoreAudioQuery.device(id))
        XCTAssertFalse(d.uid.isEmpty)
        print("default output: \(d.name) [\(d.transportName)] \(d.sampleRate) Hz \(d.outputChannels) ch, native volume \(d.hasNativeVolume), mute \(d.hasNativeMute)")
    }
}
