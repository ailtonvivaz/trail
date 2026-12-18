import Foundation
import Testing
@testable import TrailMirror

@Suite("DeviceSurface")
struct DeviceSurfaceTests {
    private let failure = DeviceSurfaceFailure(token: "f")
    private let holder = DeviceSurfaceHolder(executable: nil, dataHome: "/Users/a/.trail")

    private func resolve(
        hostUnreachable: Bool = false,
        _ power: DeviceSurfaceInput.Power = .ready,
        cached: Bool = false,
        takingOver: Bool = false,
        holder: DeviceSurfaceHolder? = nil,
        watching: Bool = false,
        mirror: DeviceSurfaceInput.Mirror = .connecting,
        paused: Bool = false
    ) -> DeviceSurface? {
        DeviceSurface.resolve(DeviceSurfaceInput(
            hostUnreachable: hostUnreachable, power: power, showsCachedFrame: cached,
            isTakingOver: takingOver, holder: holder, watchingOtherTrail: watching,
            mirror: mirror, mirrorPaused: paused
        ))
    }

    @Test func liveReadyDeviceHasNoSurface() {
        #expect(resolve() == nil)
    }

    @Test func hostUnreachableBeatsEverything() {
        #expect(resolve(hostUnreachable: true, .stopped, holder: holder, paused: true) == .hostUnreachable)
    }

    @Test func devicePowerStatesCoverTheRest() {
        #expect(resolve(.stopped, holder: holder, paused: true) == .off)
        #expect(resolve(.starting) == .starting)
        #expect(resolve(.stopping) == .stopping)
        #expect(resolve(.restarting, paused: true) == .restarting)
        #expect(resolve(.deleting, paused: true) == .deleting)
        #expect(resolve(.unavailable) == .unavailable)
    }

    @Test func idleShowsPreparingUnlessACachedSceneShows() {
        #expect(resolve(.idle) == .preparing)
        #expect(resolve(.idle, cached: true) == nil)
    }

    @Test func takeOverBeatsHolderBeatsFailure() {
        #expect(resolve(.failed(failure), takingOver: true, holder: holder) == .takingOver)
        #expect(resolve(.failed(failure), holder: holder) == .heldByOtherTrail(holder))
        #expect(resolve(.failed(failure), paused: true) == .workspaceFailed(failure))
    }

    @Test func watchedScreenOfTheHolderHasNoCard() {
        #expect(resolve(.failed(failure), holder: holder, watching: true) == nil)
        #expect(resolve(.failed(failure), holder: holder, watching: false) == .heldByOtherTrail(holder))
        let held = DeviceSurfaceUsage(state: .free, holder: holder)
        #expect(resolve(.notInUse(held), watching: true) == nil)
        #expect(resolve(.notInUse(held)) == .heldByOtherTrail(holder))
        // Take Over and the device's own states still come first.
        #expect(resolve(.failed(failure), takingOver: true, holder: holder, watching: true) == .takingOver)
        #expect(resolve(.stopped, holder: holder, watching: true) == .off)
    }

    @Test func failedUseCarriesItsCodeAndReason() {
        let usage = DeviceSurfaceUsage(state: .failed, failureCode: "runner_unavailable", failureReason: "runner_not_starting")
        #expect(resolve(.notInUse(usage)) == .usageFailed(code: "runner_unavailable", reason: "runner_not_starting"))
        let plain = DeviceSurfaceUsage(state: .failed, failureCode: "device_not_ready")
        #expect(resolve(.notInUse(plain)) == .usageFailed(code: "device_not_ready", reason: nil))
    }

    @Test func mirrorOnlyShowsOncePaused() {
        #expect(resolve(mirror: .reconnecting(attempt: 2)) == nil)
        #expect(resolve(mirror: .reconnecting(attempt: 2), paused: true) == .reconnecting(attempt: 2))
        #expect(resolve(mirror: .failed(failure), paused: true) == .mirrorLost(failure))
        #expect(resolve(mirror: .closed, paused: true) == .mirrorLost(nil))
        #expect(resolve(mirror: .connecting, paused: true) == .connecting)
    }

    @Test func mirrorBeatsInput() {
        #expect(resolve(.probing, paused: true) == .connecting)
        #expect(resolve(.inputUnavailable(failure), paused: true) == .connecting)
    }

    @Test func inputStates() {
        #expect(resolve(.probing) == .preparingInput)
        #expect(resolve(.probing, cached: true) == nil)
        #expect(resolve(.inputUnavailable(failure)) == .inputUnavailable(failure))
    }

    @Test func actionsFollowTheSurface() {
        #expect(DeviceSurface.off.hasActions)
        #expect(DeviceSurface.heldByOtherTrail(holder).hasActions)
        #expect(DeviceSurface.workspaceFailed(DeviceSurfaceFailure(token: "x", retryable: false)).hasActions == false)
        #expect(DeviceSurface.starting.hasActions == false)
        #expect(DeviceSurface.preparing.isPreparing)
        #expect(DeviceSurface.starting.showsProgress)
    }

    @Test func folderNameAbbreviatesHomeAndLongPaths() {
        #expect(DeviceSurfaceHolder.folderName("/Users/a/.trail", home: "/Users/a") == "~/.trail")
        #expect(DeviceSurfaceHolder.folderName("/Users/b/.trail", home: nil) == "/Users/b/.trail")
        let long = "/Volumes/External/Some/Very/Long/Path/To/The/Trail Data/folder"
        #expect(DeviceSurfaceHolder.folderName(long, home: nil) == "Trail Data/folder")
    }

    @Test func delayReportsElapsedOrCancelled() async {
        #expect(await DeviceSurfaceTiming.elapsed(after: .milliseconds(1)))
        let task = Task { await DeviceSurfaceTiming.elapsed(after: .seconds(30)) }
        task.cancel()
        #expect(await task.value == false)
    }
}
