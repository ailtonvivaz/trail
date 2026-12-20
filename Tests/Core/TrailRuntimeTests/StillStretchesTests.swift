import Testing
import TrailVideoTiming

private let second: UInt64 = 1_000_000_000
private let millisecond: UInt64 = 1_000_000

@Suite("StillStretches")
struct StillStretchesTests {
    @Test("A picture that stays two seconds with no sound is a still stretch")
    func stillPicture() {
        let picture = VideoActivity(spans: [0 ..< 0, (3 * second) ..< (3 * second)])
        let stretches = StillStretches.find(duration: 4 * second, picture: picture, sound: VideoActivity())
        #expect(stretches == [0 ..< 3 * second])
    }

    @Test("A still picture shorter than two seconds is left alone")
    func shortStill() {
        let picture = VideoActivity(spans: [0 ..< 0, (1_999 * millisecond) ..< (1_999 * millisecond)])
        let stretches = StillStretches.find(duration: 3 * second, picture: picture, sound: VideoActivity())
        #expect(stretches == [])
    }

    @Test("Sound during a still picture keeps it")
    func soundKeepsStill() {
        let picture = VideoActivity(spans: [0 ..< 0, (10 * second) ..< (10 * second)])
        let sound = VideoActivity(spans: [(4 * second) ..< (5 * second)])
        let stretches = StillStretches.find(duration: 10 * second, picture: picture, sound: sound)
        #expect(stretches == [0 ..< 4 * second, (5 * second) ..< (10 * second)])
    }

    @Test("The end of a video after its last picture is still")
    func stillEnd() {
        let picture = VideoActivity(spans: [0 ..< (1 * second)])
        let stretches = StillStretches.find(duration: 5 * second, picture: picture, sound: VideoActivity())
        #expect(stretches == [(1 * second) ..< (5 * second)])
    }

    @Test("Activity past the video's end does not count")
    func activityPastEnd() {
        let picture = VideoActivity(spans: [0 ..< 0, (9 * second) ..< (9 * second)])
        let stretches = StillStretches.find(duration: 5 * second, picture: picture, sound: VideoActivity())
        #expect(stretches == [0 ..< 5 * second])
    }

    @Test("Time nobody saw splits a stretch; a piece shorter than two seconds is dropped")
    func excluding() {
        let left = StillStretches.excluding(
            [(3 * second) ..< (6 * second)], from: [0 ..< (10 * second), (20 * second) ..< (22 * second)]
        )
        #expect(left == [0 ..< 3 * second, (6 * second) ..< (10 * second), (20 * second) ..< (22 * second)])
        #expect(StillStretches.excluding([(1 * second) ..< (9 * second)], from: [0 ..< (10 * second)]) == [])
    }

    @Test("An edit keeps half a second at each end of a stretch")
    func editableMargins() {
        let editable = StillStretches.editable([(1 * second) ..< (4 * second), (10 * second) ..< (11 * second)])
        #expect(editable == [(1_500 * millisecond) ..< (3_500 * millisecond)])
    }

    @Test("Skip removes the editable part; speed up plays it at four times", arguments: [
        (StillStretchHandling.keep, UInt64(10 * second)),
        (.skip, UInt64(10 * second - 3 * second)),
        (.speedUp, UInt64(10 * second - 3 * second + 750 * millisecond)),
    ])
    func handling(handling: StillStretchHandling, outputDuration: UInt64) {
        let map = VideoTimeMap(duration: 10 * second, stillStretches: [(2 * second) ..< (6 * second)], handling: handling)
        #expect(map.outputDuration == outputDuration)
    }
}

@Suite("VideoActivity")
struct VideoActivityTests {
    @Test("Marks closer than two seconds join into one span")
    func joins() {
        var activity = VideoActivity()
        activity.mark(at: 0)
        activity.mark(at: 1 * second)
        activity.mark(at: 2_999 * millisecond)
        activity.mark(at: 5 * second)
        #expect(activity.spans == [0 ..< 2_999 * millisecond, (5 * second) ..< (5 * second)])
    }

    @Test("A late mark lands in place and joins its neighbours")
    func lateMark() {
        var activity = VideoActivity()
        activity.mark(at: 0)
        activity.mark(at: 10 * second)
        activity.mark(at: 20 * second)
        activity.mark((8_500 * millisecond) ..< (9 * second))
        activity.mark(at: 4 * second)
        #expect(activity.spans == [
            0 ..< 0,
            (4 * second) ..< (4 * second),
            (8_500 * millisecond) ..< (10 * second),
            (20 * second) ..< (20 * second),
        ])
    }

    @Test("A long range swallows the spans it covers")
    func swallow() {
        var activity = VideoActivity(spans: [0 ..< 0, (4 * second) ..< (4 * second), (8 * second) ..< (8 * second)])
        activity.mark((3 * second) ..< (9 * second))
        #expect(activity.spans == [0 ..< 0, (3 * second) ..< (9 * second)])
    }
}

@Suite("SoundActivityMeter")
struct SoundActivityMeterTests {
    private static let rate = 1_000

    private func measure(_ samples: [Float], channels: Int = 1, start: UInt64 = 0) -> VideoActivity {
        var meter = SoundActivityMeter()
        samples.withUnsafeBufferPointer {
            meter.measure($0, channels: channels, sampleRate: Self.rate, startNanoseconds: start)
        }
        return meter.finish()
    }

    @Test("Silence below about −50 dBFS marks nothing")
    func silence() {
        #expect(measure(Array(repeating: 0.003, count: 3_000)).spans == [])
    }

    @Test("An audible window is marked with a tenth of a second on each side")
    func audibleWindow() {
        var samples = [Float](repeating: 0, count: 3_000)
        samples[1_005] = 0.5
        #expect(measure(samples).spans == [(900 * millisecond) ..< (1_120 * millisecond)])
    }

    @Test("Any channel that is loud makes the window audible")
    func loudChannel() {
        var samples = [Float](repeating: 0, count: 200)
        samples[41] = -0.2
        #expect(measure(samples, channels: 2).spans == [0 ..< (140 * millisecond)])
    }

    @Test("A sample that is not a number counts as sound")
    func notANumber() {
        var samples = [Float](repeating: 0, count: 100)
        samples[50] = .nan
        #expect(measure(samples).spans == [0 ..< (160 * millisecond)])
    }

    @Test("Windows follow the video's clock across blocks")
    func acrossBlocks() {
        var meter = SoundActivityMeter()
        let quiet = [Float](repeating: 0, count: 10)
        let loud = [Float](repeating: 0.1, count: 10)
        quiet.withUnsafeBufferPointer { meter.measure($0, channels: 1, sampleRate: Self.rate, startNanoseconds: 0) }
        loud.withUnsafeBufferPointer {
            meter.measure($0, channels: 1, sampleRate: Self.rate, startNanoseconds: 10 * millisecond)
        }
        #expect(meter.finish().spans == [0 ..< (120 * millisecond)])
    }

    @Test("Time whose sound is unknown counts as sound")
    func unknown() {
        var meter = SoundActivityMeter()
        meter.markUnknown((5 * second) ..< (6 * second))
        #expect(meter.finish().spans == [(4_900 * millisecond) ..< (6_100 * millisecond)])
    }
}
