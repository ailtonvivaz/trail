import Foundation
import TrailRuntime

/// What the "new simulator" choices are made of: device models and iOS systems, from the data
/// detection already reads (`simctl list -j runtimes` / `devicetypes`, Apple's download index).
/// Nothing here spawns or reads the disk.
enum IOSSetupCatalog {
    /// Marketing generations of downloadable runtimes the catalog lists (27, 26, 18, 17 on an
    /// Xcode 27 Mac): the index goes back to iOS 12, which nobody sets up a new simulator for.
    static let downloadableMajors = 4

    /// `SimRuntime.iOS-27-2`: a regular iOS runtime. Special runtimes (`iOS-27-2-iPhone19-4`, one
    /// device) and other platforms are not offered.
    static func isStandardIOSRuntime(_ identifier: String?) -> Bool {
        guard let identifier, let range = identifier.range(of: "SimRuntime.iOS-") else { return false }
        let rest = identifier[range.upperBound...]
        return !rest.isEmpty && rest.split(separator: "-").allSatisfy { Int($0) != nil }
    }

    /// iPhone and iPad types, newest first: the first runtime that supports the type
    /// (`minRuntimeVersion`) orders them, then "Pro" before the base model by name.
    static func models(
        candidates: [IOSSetupProbe.DeviceTypeRef],
        types: IOSSetupProbe.DeviceTypeList?
    ) -> [PlatformSetupModel] {
        let minimum = Dictionary(
            (types?.devicetypes ?? []).compactMap { type in
                type.identifier.map { ($0, type.minRuntimeVersion ?? 0) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        let phonesAndTablets = candidates.compactMap { candidate -> (PlatformSetupModel, Int, Int)? in
            guard let family = candidate.productFamily, family == "iPhone" || family == "iPad",
                  let name = candidate.name, let identifier = candidate.identifier
            else { return nil }
            return (PlatformSetupModel(id: identifier, name: name), minimum[identifier] ?? 0, family == "iPhone" ? 0 : 1)
        }
        return phonesAndTablets.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            if lhs.2 != rhs.2 { return lhs.2 < rhs.2 }
            return lhs.0.name.compare(rhs.0.name, options: .numeric) == .orderedDescending
        }.map(\.0)
    }

    /// Every iPhone and iPad type the host knows, newest first: the models of the catalog. Which
    /// of them a system runs is `PlatformSetupSystem.modelIDs`.
    /// `fallback` stands in when the host listed no types.
    static func allModels(
        types: IOSSetupProbe.DeviceTypeList?,
        fallback: [IOSSetupProbe.DeviceTypeRef] = []
    ) -> [PlatformSetupModel] {
        let known = (types?.devicetypes ?? []).map {
            IOSSetupProbe.DeviceTypeRef(name: $0.name, identifier: $0.identifier, productFamily: $0.productFamily)
        }
        return models(candidates: known.isEmpty ? fallback : known, types: types)
    }

    /// The ids of the iPhone and iPad types a system runs: an installed runtime's own list, else
    /// the host's types filtered by the version. Nil when neither is known (every model is offered).
    static func modelIDs(
        version: String,
        runtime: IOSSetupProbe.RuntimeList.Runtime?,
        types: IOSSetupProbe.DeviceTypeList?
    ) -> [String]? {
        var supported = runtime?.supportedDeviceTypes ?? []
        if supported.isEmpty, let types { supported = IOSSetupProbe.deviceTypes(types, supportedBy: version) }
        let ids = supported.compactMap { type -> String? in
            guard let family = type.productFamily, family == "iPhone" || family == "iPad" else { return nil }
            return type.identifier
        }
        return ids.isEmpty ? nil : ids
    }

    /// Installed iOS runtimes plus the downloadable releases of the recent generations, newest
    /// first. A downloadable newer than the Xcode's SDK is marked `xcode_unsupported` (it needs a
    /// newer Xcode); nothing else about support is derivable, so nothing else is marked.
    static func systems(
        installed: [IOSSetupProbe.RuntimeList.Runtime],
        index: [SimulatorDownloadable],
        match: IOSSetupProbe.Match?,
        types: IOSSetupProbe.DeviceTypeList? = nil
    ) -> [PlatformSetupSystem] {
        var systems: [PlatformSetupSystem] = []
        var seenBuilds = Set<String>()
        for runtime in installed where isStandardIOSRuntime(runtime.identifier) && runtime.isAvailable != false {
            guard let version = runtime.version, let build = runtime.buildversion,
                  seenBuilds.insert(build).inserted
            else { continue }
            systems.append(PlatformSetupSystem(
                version: version, build: build, installed: true,
                modelIDs: modelIDs(version: version, runtime: runtime, types: types)
            ))
        }

        let releases = releaseDownloadables(index, match: match)
        let majors = Set(releases.compactMap { $0.version.flatMap(major) })
            .sorted(by: >).prefix(downloadableMajors)
        for entry in releases {
            guard let version = entry.version, let generation = major(version), majors.contains(generation),
                  !seenBuilds.contains(entry.build),
                  !systems.contains(where: { $0.version == version && $0.installed })
            else { continue }
            seenBuilds.insert(entry.build)
            let newerThanXcode = match?.sdkVersion.map {
                version.compare($0, options: .numeric) == .orderedDescending
            } ?? false
            systems.append(PlatformSetupSystem(
                version: version,
                build: entry.build,
                installed: false,
                downloadBytes: entry.fileSize,
                unsupportedReason: newerThanXcode ? .xcodeUnsupported : nil,
                modelIDs: modelIDs(version: version, runtime: nil, types: types)
            ))
        }
        return systems.sorted {
            let order = ($0.version).compare($1.version, options: .numeric)
            if order != .orderedSame { return order == .orderedDescending }
            return $0.installed && !$1.installed
        }
    }

    /// One build per version: the Xcode's matched build for its own version, else the release
    /// (not beta, not release candidate) with the plainest build number.
    private static func releaseDownloadables(
        _ index: [SimulatorDownloadable],
        match: IOSSetupProbe.Match?
    ) -> [SimulatorDownloadable] {
        var byVersion: [String: [SimulatorDownloadable]] = [:]
        for entry in index {
            guard let version = entry.version else { continue }
            byVersion[version, default: []].append(entry)
        }
        var chosen: [SimulatorDownloadable] = []
        for (_, entries) in byVersion {
            if let build = match?.build, let matched = SimulatorDownloadIndex.pick(build: build, from: entries) {
                chosen.append(matched)
                continue
            }
            let releases = entries.filter { $0.isRelease }
            guard let first = releases.sorted(by: plainerBuild).first else { continue }
            if let best = SimulatorDownloadIndex.pick(build: first.build, from: releases) { chosen.append(best) }
        }
        return chosen
    }

    private static func plainerBuild(_ lhs: SimulatorDownloadable, _ rhs: SimulatorDownloadable) -> Bool {
        let left = (lhs.build.last?.isLowercase == true, lhs.build.count)
        let right = (rhs.build.last?.isLowercase == true, rhs.build.count)
        if left.0 != right.0 { return !left.0 }
        if left.1 != right.1 { return left.1 < right.1 }
        return lhs.build < rhs.build
    }

    static func major(_ version: String) -> Int? {
        version.split(separator: ".").first.flatMap { Int($0) }
    }

    /// The system `systemVersion` names: a version (`18.6`) or a build (`22G86`) of the catalog.
    static func system(named text: String, in systems: [PlatformSetupSystem]) -> PlatformSetupSystem? {
        systems.first { $0.build == text } ?? systems.first { $0.version == text }
    }

    /// `name`, else `name 2`, `name 3`…: the first not in `taken`.
    static func uniqueName(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        var counter = 2
        while taken.contains("\(name) \(counter)") { counter += 1 }
        return "\(name) \(counter)"
    }
}
