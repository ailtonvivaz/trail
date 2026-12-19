import Testing
@testable import TrailMedia

@Suite("Fold video frame schedule")
@MainActor
struct FoldVideoScheduleTests {
    private func schedule(
        timeline: VideoTimeline = .init(holds: [], uprights: [], actions: [], foldable: true),
        captions: [VideoCaption] = [],
        showsTouches: Bool = true
    ) -> FoldVideoSchedule {
        FoldVideoSchedule(timeline: timeline, captions: captions, showsTouches: showsTouches, duration: 2_000_000_000)
    }

    @Test("An alert lasting a single panel frame keeps both edges while the camera moves", arguments: [60, 120])
    func briefAlert(hz: Int) {
        var clock = schedule()
        let pictures = (1...4).map { UInt64($0) * 1_000_000_000 / UInt64(hz) }
        var last: UInt64 = 0
        for picture in pictures {
            let next = clock.next(after: last, panel: picture, blanking: nil, cameraMoving: true)
            #expect(next == picture)
            last = picture
        }
    }

    @Test("A static companion goes dark at its deadline, with only the closing picture afterwards")
    func idle() {
        var clock = schedule()
        let blank = clock.next(after: 0, panel: nil, blanking: 1_500_000_000, cameraMoving: false)
        let close = clock.next(after: 1_500_000_000, panel: nil, blanking: nil, cameraMoving: false)
        let end = clock.next(after: 1_999_000_000, panel: nil, blanking: nil, cameraMoving: false)
        #expect(blank == 1_500_000_000)
        #expect(close == 1_999_000_000)
        #expect(end == nil)
    }

    @Test("A picture within the last millisecond survives, one at the end lies outside the recording")
    func finalPicture() {
        var clock = schedule()
        let picture = clock.next(after: 1_999_000_000, panel: 1_999_500_000, blanking: nil, cameraMoving: false)
        let end = clock.next(after: 1_999_500_000, panel: 2_000_000_000, blanking: nil, cameraMoving: false)
        #expect(picture == 1_999_500_000)
        #expect(end == nil)
    }

    @Test("Caption boundaries interrupt a still picture and share a timestamp with a panel update")
    func caption() {
        var clock = schedule(captions: [VideoCaption(text: "Orders", start: 0.125, end: 0.5)])
        let show = clock.next(after: 0, panel: 500_000_000, blanking: nil, cameraMoving: false)
        let hide = clock.next(after: 125_000_000, panel: 500_000_000, blanking: nil, cameraMoving: false)
        let resume = clock.next(after: 500_000_000, panel: 900_000_000, blanking: nil, cameraMoving: false)
        #expect([show, hide, resume] == [125_000_000, 500_000_000, 900_000_000])
    }

    @Test("Only visible touches animate between panel pictures")
    func touch() throws {
        let timeline = VideoTimeline(holds: [], uprights: [], actions: [
            .init(t: 100_000_000, name: "tap", driver: "agent", points: [.init(x: 0.5, y: 0.5, ms: 0)], durationMilliseconds: 0),
        ], foldable: true)
        var visible = schedule(timeline: timeline)
        var hidden = schedule(timeline: timeline, showsTouches: false)
        let start = visible.next(after: 0, panel: 900_000_000, blanking: nil, cameraMoving: false)
        let animated = visible.next(after: 100_000_000, panel: 900_000_000, blanking: nil, cameraMoving: false)
        let skip = hidden.next(after: 0, panel: 900_000_000, blanking: nil, cameraMoving: false)
        #expect(start == 100_000_000)
        let tick = try #require(animated)
        #expect((100_000_001..<150_000_000).contains(tick))
        #expect(skip == 900_000_000)
    }

    @Test("A change of lit panel starts and animates the new pose before the next picture")
    func pose() throws {
        var timeline = VideoTimeline(holds: [], uprights: [], actions: [], foldable: true)
        timeline.lits = [
            .init(t: 0, panel: .cover, contentRotation: 0, holding: "portrait"),
            .init(t: 800_000_000, panel: .inner, contentRotation: 0, holding: "portrait"),
        ]
        var clock = schedule(timeline: timeline)
        let start = clock.next(after: 0, panel: 1_500_000_000, blanking: nil, cameraMoving: false)
        let animated = clock.next(after: 800_000_000, panel: 1_500_000_000, blanking: nil, cameraMoving: false)
        #expect(start == 800_000_000)
        let tick = try #require(animated)
        #expect((800_000_001..<850_000_000).contains(tick))
    }

    @Test("Camera motion needs an extra picture only for a gap longer than 50 ms")
    func camera() throws {
        var clock = schedule()
        let exact = clock.next(after: 0, panel: 50_000_000, blanking: nil, cameraMoving: true)
        let extra = clock.next(after: 50_000_000, panel: 100_000_001, blanking: nil, cameraMoving: true)
        #expect(exact == 50_000_000)
        let tick = try #require(extra)
        #expect((50_000_001..<100_000_000).contains(tick))
    }
}
