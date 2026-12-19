import Darwin
import Foundation
import Testing
@testable import TrailIOSSimulator

@Suite("Simulator sound after Core Audio restarts")
struct IOSSimulatorSoundTests {
    @Test("A simulator booted before Core Audio last started has lost its sound; one booted after has not")
    func bootOrder() {
        let coreAudio = Date(timeIntervalSince1970: 1_000)
        #expect(IOSSimulatorSound.lostSound(simulatorBoot: coreAudio.addingTimeInterval(-1), coreAudioStart: coreAudio))
        #expect(!IOSSimulatorSound.lostSound(simulatorBoot: coreAudio.addingTimeInterval(1), coreAudioStart: coreAudio))
    }

    @Test("A simulator that is not running has not lost sound")
    func notRunning() {
        #expect(!IOSSimulatorSound.lostSound(udid: UUID().uuidString))
    }

    @Test("The process table gives this process's name, start time and arguments")
    func processTable() throws {
        let pid = getpid()
        let start = try #require(HostProcesses.startTime(of: pid))
        #expect(start <= Date())
        #expect(HostProcesses.name(of: pid) != nil)
        #expect(HostProcesses.allPIDs().contains(pid))
        #expect(!HostProcesses.arguments(of: pid).isEmpty)
        #expect(HostProcesses.launchdSimPID(udid: UUID().uuidString) == nil)
    }
}
