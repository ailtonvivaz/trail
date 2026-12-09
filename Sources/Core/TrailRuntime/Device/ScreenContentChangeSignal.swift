import Foundation

/// A Session connection that can tell when what is on screen may have changed, so an observer
/// of the screen trees (Perception, accessibility) re-reads on a platform signal instead of on a
/// blind timer.
///
/// Optional: a connection without it is observed on the observer's interval alone. A signal
/// carries no value, only "read again"; it may fire for a change the read does not show (the
/// reader drops equal values), and should not miss one it can see. It must not cost a device
/// round trip per signal.
public protocol ScreenContentChangeObserving: DeviceSessionConnection {
    /// Signals until the stream is dropped or its consumer is cancelled. It ends by itself when
    /// the platform source or the Session goes away (a reboot, a lock that replaces the Runner).
    /// Fails `capability_unavailable` where the platform has no such signal.
    func screenContentChanges() async throws -> AsyncStream<Void>
}

/// A Session connection that can tell when the screen's geometry may have changed: the device
/// turned (by Trail, a CLI, the Emulator's or Device Hub's controls, the guest itself), a panel of
/// a foldable lit up, or the display was resized. Optional, like `ScreenContentChangeObserving`;
/// a signal carries no value, only "read the geometry again", and may fire for a change that
/// leaves the geometry as it was (the reader drops equal values).
public protocol ScreenGeometryChangeObserving: DeviceSessionConnection {
    /// Signals until the stream is dropped or its consumer is cancelled; ends with the source.
    /// Fails `capability_unavailable` where the platform has no such signal.
    func screenGeometryChanges() async throws -> AsyncStream<Void>
}

/// A Session connection that can tell when an application's runtime permission was granted or
/// revoked, wherever it came from (the permission dialog, Settings, a shell). Optional, like
/// `ScreenContentChangeObserving`; a signal carries no value, only "read again".
public protocol RuntimePermissionChangeObserving: DeviceSessionConnection {
    /// Signals until the stream is dropped or its consumer is cancelled; ends with the source.
    func runtimePermissionChanges() async throws -> AsyncStream<Void>
}

/// A Session connection that can tell when the device's language, region, time zone or time
/// changed, wherever it came from (its Settings app, a shell). Optional; a signal carries no
/// value, only "read again".
public protocol RegionalSettingsChangeObserving: DeviceSessionConnection {
    /// Signals until the stream is dropped or its consumer is cancelled; ends with the source.
    func regionalSettingsChanges() async throws -> AsyncStream<Void>
}

/// A Session connection that can tell when the device's accessibility, display or screen reader
/// settings changed, wherever it came from (its Settings app, a shell). Optional; a signal carries
/// no value, only "read again", and may fire for a setting the readers do not show.
public protocol SystemSettingsChangeObserving: DeviceSessionConnection {
    /// Signals until the stream is dropped or its consumer is cancelled; ends with the source.
    func systemSettingsChanges() async throws -> AsyncStream<Void>
}

/// A Session connection that can tell when the device's own location fix moved, wherever it came
/// from (the platform's location UI, a shell, a route). Optional; a signal carries no value, only
/// "read again".
public protocol DeviceLocationChangeObserving: DeviceSessionConnection {
    /// Signals until the stream is dropped or its consumer is cancelled; ends with the source.
    func deviceLocationChanges() async throws -> AsyncStream<Void>
}

/// A Session connection that can tell when its screen reader said something (an utterance, an
/// announcement, a focus move): read the speech journal again. Optional; a signal carries no
/// value. Opened through `observeConnectionSignal`, so a failure never retires the Session.
public protocol DeviceScreenReaderSpeechChangeObserving: DeviceSessionConnection {
    /// Signals until the stream is dropped or its consumer is cancelled; ends with the source.
    func screenReaderSpeechChanges() async throws -> AsyncStream<Void>
}

/// A Session connection that can tell when an application was installed, updated or removed on
/// the device, wherever it came from. Optional; a signal carries no value, only "read again".
public protocol ApplicationInventoryChangeObserving: DeviceSessionConnection {
    /// Signals until the stream is dropped or its consumer is cancelled; ends with the source.
    func applicationInventoryChanges() async throws -> AsyncStream<Void>
}
