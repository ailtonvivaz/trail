import Testing
@testable import TrailDesktop

@Suite("Main window empty state")
struct MainWindowEmptyStateTests {
    @Test("A live setup job prepares the first device; otherwise no devices yet")
    func choice() {
        #expect(MainWindowEmptyState(hasLiveSetupJob: true) == .preparing)
        #expect(MainWindowEmptyState(hasLiveSetupJob: false) == .noDevices)
    }

    @Test("The configuration gate yields only when the footer shows setup and no newer Trail blocks")
    func gate() {
        #expect(MainWindowEmptyState.gateYields(
            requiresConfiguration: true, isBlockedByNewerTrail: false, hasSetupFooterRow: true))
        #expect(!MainWindowEmptyState.gateYields(
            requiresConfiguration: true, isBlockedByNewerTrail: false, hasSetupFooterRow: false))
        #expect(!MainWindowEmptyState.gateYields(
            requiresConfiguration: true, isBlockedByNewerTrail: true, hasSetupFooterRow: true))
        #expect(!MainWindowEmptyState.gateYields(
            requiresConfiguration: false, isBlockedByNewerTrail: false, hasSetupFooterRow: true))
    }
}
