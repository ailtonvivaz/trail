import Foundation
import ObjectiveC
import TrailRuntime

/// Resolves a `SimDevice` through the in-process CoreSimulator service context of one toolchain.
///
/// Requires `IOSSimulatorPrivateFrameworks` to have loaded CoreSimulator. Failures that are not
/// about the device itself use `unavailableCode`, so each consumer keeps its public error contract.
enum IOSSimulatorCoreSimulatorDevice {
    static let bootedState: UInt = 3

    static func resolve(
        udid: String,
        toolchain: IOSSimulatorToolchain,
        requireBooted: Bool,
        unavailableCode: TrailErrorCode
    ) throws -> NSObject {
        let deviceSet = try defaultDeviceSet(toolchain: toolchain, unavailableCode: unavailableCode)
        guard let devices = deviceSet.value(forKey: "availableDevices") as? [NSObject],
              let device = devices.first(where: {
                  ($0.value(forKey: "UDID") as? NSUUID)?.uuidString == udid
              })
        else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The iOS Simulator was not found through CoreSimulator."
            )
        }
        if requireBooted {
            let state = (device.value(forKey: "state") as? NSNumber)?.uintValue
            guard state == bootedState else {
                throw TrailError(
                    code: .deviceNotReady,
                    message: "The iOS Simulator is not booted.",
                    retryable: true
                )
            }
        }
        return device
    }

    /// CoreSimulator's live device set: its devices and their states follow the service.
    static func defaultDeviceSet(
        toolchain: IOSSimulatorToolchain,
        unavailableCode: TrailErrorCode
    ) throws -> NSObject {
        func unavailable(_ message: String) -> TrailError {
            TrailError(code: unavailableCode, message: message)
        }
        guard let contextClass = NSClassFromString("SimServiceContext") else {
            throw unavailable("CoreSimulator service context is unavailable.")
        }
        let sharedSelector = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
        guard let metaclass = object_getClass(contextClass),
              let sharedImplementation = class_getMethodImplementation(metaclass, sharedSelector)
        else {
            throw unavailable("CoreSimulator service context cannot be created.")
        }
        typealias SharedFn = @convention(c) (
            AnyClass,
            Selector,
            AnyObject,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> AnyObject?
        let sharedFunction = unsafeBitCast(sharedImplementation, to: SharedFn.self)
        var error: NSError?
        guard let context = sharedFunction(
            contextClass,
            sharedSelector,
            toolchain.developerDirectory as NSString,
            &error
        ) as? NSObject else {
            throw unavailable("CoreSimulator service context failed to initialize.")
        }
        let setSelector = NSSelectorFromString("defaultDeviceSetWithError:")
        guard let setImplementation = class_getMethodImplementation(
            Swift.type(of: context),
            setSelector
        ) else {
            throw unavailable("CoreSimulator default device set is unavailable.")
        }
        typealias SetFn = @convention(c) (
            AnyObject,
            Selector,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> AnyObject?
        let setFunction = unsafeBitCast(setImplementation, to: SetFn.self)
        guard let deviceSet = setFunction(context, setSelector, &error) as? NSObject else {
            throw unavailable("CoreSimulator default device set is unavailable.")
        }
        return deviceSet
    }

    /// Posts one Darwin notification into the guest's notify namespace (`notifyutil -p`).
    static func postDarwinNotification(name: String, device: NSObject) throws {
        let selector = NSSelectorFromString("postDarwinNotification:error:")
        guard let implementation = class_getMethodImplementation(
            Swift.type(of: device),
            selector
        ), device.responds(to: selector) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "CoreSimulator does not expose guest notification posting."
            )
        }
        typealias PostFn = @convention(c) (
            AnyObject,
            Selector,
            NSString,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> Bool
        var error: NSError?
        let ok = unsafeBitCast(implementation, to: PostFn.self)(
            device,
            selector,
            name as NSString,
            &error
        )
        guard ok else {
            throw TrailError(
                code: .deviceNotReady,
                message: "CoreSimulator could not post the guest notification.",
                retryable: true,
                details: [.init(key: "cause", value: error?.domain ?? "unknown")]
            )
        }
    }
}
