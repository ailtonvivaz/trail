/// Picks the Metro target that belongs to one app on one device.
///
/// One Metro serves every device and app pointed at it (live: an iOS simulator and an Android
/// emulator on the same `127.0.0.1:8081`), so the target is chosen by application id first and
/// device identity second. The name only narrows the candidates of a physical device; which one
/// is this device's is proven by its log (`ReactNativeTargetOwnership`). When identity cannot tell
/// devices apart the answer is `ambiguous`; Trail never guesses.
public enum ReactNativeTargetMatcher {
    public enum Match: Hashable, Sendable {
        case matched(MetroTarget)
        case notFound
        case ambiguous([MetroTarget])
    }

    public static func match(
        _ targets: [MetroTarget],
        applicationID: String,
        identity: ReactNativeDeviceIdentity
    ) -> Match {
        let distinct = candidates(targets, applicationID: applicationID, identity: identity)
        switch distinct.count {
        case 0: return .notFound
        case 1: return .matched(distinct[0])
        default: return .ambiguous(distinct)
        }
    }

    /// This app's targets whose reported device may be this one, one per app instance (the newest
    /// page), in a stable order.
    public static func candidates(
        _ targets: [MetroTarget],
        applicationID: String,
        identity: ReactNativeDeviceIdentity
    ) -> [MetroTarget] {
        let candidates = targets.filter { $0.appID == applicationID && belongs($0, to: identity) }
        var newestByDevice: [String: MetroTarget] = [:]
        for target in candidates {
            let key = target.instanceKey
            if let current = newestByDevice[key], current.pageNumber >= target.pageNumber { continue }
            newestByDevice[key] = target
        }
        return newestByDevice.values.sorted { $0.id < $1.id }
    }

    static func belongs(_ target: MetroTarget, to identity: ReactNativeDeviceIdentity) -> Bool {
        let name = target.deviceName ?? ""
        switch identity.platform {
        case .ios:
            // RN reports `UIDevice.name`: a Simulator's name, a physical iPhone's own name with the
            // user-assigned-name entitlement, else the generic "iPhone" (iOS 16+). The title ends
            // with the same name in parentheses; either may carry it.
            let reported = [target.deviceName, Self.parenthesizedSuffix(of: target.title)].compactMap { $0 }
            return reported.contains { reported in
                if reported == identity.name {
                    // A device named like the generic name another physical iPhone's app reports
                    // cannot tell the two apart by name; only its log can.
                    return identity.requiresOwnershipProof || !identity.contestedNames.contains(reported)
                }
                return identity.alternativeNames.contains(reported) && !identity.excludedNames.contains(reported)
            }
        case .android:
            // RN reports e.g. "sdk_gphone64_arm64 - 16 - API 36" and a title of
            // "Google sdk_gphone64_arm64"; a physical device "moto g54 5G - 15 - API 35" and
            // "com.trail.sample (motorola moto g54 5G)". The model appears as whole words in either,
            // and a physical device's model may have several.
            return containsWords(identity.name, in: name) || containsWords(identity.name, in: target.title)
        }
    }

    /// "com.trail.sample (iPhone 17 Pro (rn-devtools))" → "iPhone 17 Pro (rn-devtools)".
    static func parenthesizedSuffix(of title: String) -> String? {
        guard title.hasSuffix(")"), let open = title.firstIndex(of: "(") else { return nil }
        return String(title[title.index(after: open) ..< title.index(before: title.endIndex)])
    }

    /// Whether `phrase`'s words appear contiguous among `text`'s words (spaces and parentheses
    /// separate words): "moto g54 5G" is in "motorola moto g54 5G", "moto g5" is not.
    static func containsWords(_ phrase: String, in text: String) -> Bool {
        let separators: (Character) -> Bool = { $0 == " " || $0 == "(" || $0 == ")" }
        let needle = phrase.split(whereSeparator: separators)
        guard !needle.isEmpty else { return false }
        let words = text.split(whereSeparator: separators)
        guard words.count >= needle.count else { return false }
        return (0 ... words.count - needle.count).contains { start in
            words[start ..< start + needle.count].elementsEqual(needle)
        }
    }
}
