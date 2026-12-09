import CoreVideo
import TrailLogging
import Darwin
import Foundation
import TrailMedia

/// A device's 3D scene kept after its workspace closed: the renderer with its last picture, and
/// the pose and panel it showed. The picture's own frame is kept too, so a return that waits too
/// long for the live video can show it again out of focus (`FoldMirrorController.cachedFrameOverdue`).
struct FoldIdleScene {
    let deviceID: String
    let device: FoldDeviceModel
    let renderer: FoldSceneRenderer
    let pose: FoldPose?
    let panel: FoldPanel?
    var frame: CVPixelBuffer?
    var frameRotation: ScreenContentRotation?
}

/// The idle scenes of the foldables left last, one per device, so coming back to any of them
/// shows its last picture at once instead of loading the model again. Bounded: the oldest goes
/// when a new one would pass `capacity`.
@MainActor
struct FoldIdleSceneCache {
    static let defaultCapacity = 3

    let capacity: Int
    /// Oldest first.
    private var scenes: [FoldIdleScene] = []

    init(capacity: Int = Self.defaultCapacity) {
        self.capacity = capacity
    }

    /// Takes out the scene of `deviceID`, only for the same hardware model.
    mutating func take(deviceID: String, model: FoldDeviceModel) -> FoldIdleScene? {
        guard let index = scenes.firstIndex(where: { $0.deviceID == deviceID }) else { return nil }
        let scene = scenes.remove(at: index)
        guard scene.device == model else {
            MirrorLog.fold.debug("Fold idle scene dropped: model changed device=\(deviceID, privacy: .id)")
            return nil
        }
        let kept = scenes.count
        MirrorLog.fold.debug(
            "Fold idle scene reused device=\(deviceID, privacy: .id) kept=\(kept, privacy: .public) footprintMB=\(Self.footprintMB(), privacy: .public)"
        )
        return scene
    }

    /// Keeps `scene` as the newest, replacing an older one of the same device.
    mutating func store(_ scene: FoldIdleScene) {
        scenes.removeAll { $0.deviceID == scene.deviceID }
        scenes.append(scene)
        while scenes.count > capacity {
            let evicted = scenes.removeFirst()
            MirrorLog.fold.debug("Fold idle scene evicted device=\(evicted.deviceID, privacy: .id)")
        }
        let kept = scenes.count
        MirrorLog.fold.debug(
            "Fold idle scene kept device=\(scene.deviceID, privacy: .id) kept=\(kept, privacy: .public) footprintMB=\(Self.footprintMB(), privacy: .public)"
        )
    }

    /// The process's physical footprint, as Activity Monitor's Memory column shows it.
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / 1_048_576)
    }
}
