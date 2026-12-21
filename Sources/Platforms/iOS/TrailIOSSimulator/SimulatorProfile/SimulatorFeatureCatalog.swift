import Foundation
import TrailRuntime

/// What the person asked for: every feature off, except the ones they turned on.
public struct SimulatorProfileRequest: Hashable, Sendable {
    /// Features to keep on. A hidden feature here is ignored: it is never the person's to turn on.
    public let enabledFeatures: Set<SimulatorFeatureID>
    /// Features to keep off even when an inherited choice turned them on.
    public let disabledFeatures: Set<SimulatorFeatureID>
    /// Advanced escape hatch: labels that stay loaded whatever the features say.
    public let keepLabels: Set<String>

    public init(
        enabledFeatures: Set<SimulatorFeatureID> = [],
        disabledFeatures: Set<SimulatorFeatureID> = [],
        keepLabels: Set<String> = []
    ) {
        self.enabledFeatures = enabledFeatures
        self.disabledFeatures = disabledFeatures
        self.keepLabels = keepLabels
    }
}

public struct SimulatorProfileResolution: Hashable, Sendable {
    /// The labels Trail is going to keep from loading, sorted, with nothing excluded left in.
    public let desiredDisabledLabels: [String]
    public let enabledFeatures: [SimulatorFeatureID]
    public let disabledFeatures: [SimulatorFeatureID]
    /// Features kept on although the request wanted them off, because an enabled feature needs
    /// them. Reported, never silent.
    public let featuresForcedOnByDependency: [SimulatorFeatureID]
    /// Labels of disabled features that this runtime build has no job for: ignored, reported.
    public let missingInRuntime: [String]
    /// Identifiers in the request that the catalog does not know.
    public let unknownFeatures: [SimulatorFeatureID]

    public var isEmpty: Bool { desiredDisabledLabels.isEmpty }
}

/// The versioned list of features Trail can turn off in an iOS Simulator, and the two lists it may
/// never touch.
///
/// Resolution is pure: it takes a request and the labels a runtime actually has, and answers which
/// labels to keep from loading. Everything that talks to a device lives elsewhere.
public struct SimulatorFeatureCatalog: Hashable, Sendable {
    public let version: Int
    /// Runtime builds this catalog was proved not to work on: they boot stock as
    /// `unsupported-runtime`. Every other build gets the slim boot.
    public let blockedRuntimeBuilds: Set<String>
    /// In the order a surface lists them: most likely used by an app first.
    public let features: [SimulatorFeature]
    /// Labels that wedge the guest or that Apple keeps always-enabled.
    public let forbiddenLabels: Set<String>
    public let forbiddenLabelPrefixes: [String]
    /// Labels Trail itself needs, or that this mechanism cannot address.
    public let outOfCatalogLabels: Set<String>
    public let outOfCatalogLabelPrefixes: [String]

    private let featuresByID: [SimulatorFeatureID: SimulatorFeature]

    public init(
        version: Int,
        blockedRuntimeBuilds: Set<String>,
        features: [SimulatorFeature],
        forbiddenLabels: Set<String>,
        forbiddenLabelPrefixes: [String] = [],
        outOfCatalogLabels: Set<String>,
        outOfCatalogLabelPrefixes: [String] = []
    ) {
        self.version = version
        self.blockedRuntimeBuilds = blockedRuntimeBuilds
        self.features = features
        self.forbiddenLabels = forbiddenLabels
        self.forbiddenLabelPrefixes = forbiddenLabelPrefixes
        self.outOfCatalogLabels = outOfCatalogLabels
        self.outOfCatalogLabelPrefixes = outOfCatalogLabelPrefixes
        featuresByID = Dictionary(features.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public func feature(_ id: SimulatorFeatureID) -> SimulatorFeature? { featuresByID[id] }

    public var featureIDs: Set<SimulatorFeatureID> { Set(featuresByID.keys) }

    /// The features a person can turn on or off, in the catalog's order.
    public var listedFeatures: [SimulatorFeature] { features.filter { !$0.hidden } }

    /// Every label the catalog claims, across all features.
    public var catalogedLabels: Set<String> {
        features.reduce(into: Set<String>()) { $0.formUnion($1.labels) }
    }

    public func supportsRuntimeBuild(_ build: String) -> Bool {
        !blockedRuntimeBuilds.contains(build)
    }

    /// A label Trail must never write into the override store, whatever a profile says.
    public func isExcluded(_ label: String) -> Bool {
        forbiddenLabels.contains(label)
            || outOfCatalogLabels.contains(label)
            || forbiddenLabelPrefixes.contains(where: label.hasPrefix)
            || outOfCatalogLabelPrefixes.contains(where: label.hasPrefix)
    }

    /// Resolves a request into the labels to keep from loading.
    ///
    /// A label shared by two features stays loaded while either of them is on, so turning one
    /// feature off never pulls a job out from under another. `availableLabels` is the
    /// runtime's own inventory: a label with no job in this build is dropped and reported instead
    /// of written blindly, because Trail could not bring it back either.
    public func resolve(
        _ request: SimulatorProfileRequest,
        availableLabels: Set<String>? = nil
    ) -> SimulatorProfileResolution {
        let known = featureIDs
        let unknown = (request.enabledFeatures.union(request.disabledFeatures)).subtracting(known)

        let hidden = Set(features.filter(\.hidden).map(\.id))
        var on = request.enabledFeatures
            .intersection(known)
            .subtracting(request.disabledFeatures)
            .subtracting(hidden)
        var off = known.subtracting(on)

        // An enabled feature drags in what it depends on; the caller sees which ones that was.
        var forcedOn: Set<SimulatorFeatureID> = []
        var pending = Array(on)
        while let id = pending.popLast() {
            for required in featuresByID[id]?.requires ?? [] where off.contains(required) {
                off.remove(required)
                on.insert(required)
                forcedOn.insert(required)
                pending.append(required)
            }
        }

        let enabledLabels = on.reduce(into: Set<String>()) { $0.formUnion(featuresByID[$1]?.labels ?? []) }
        let disabledLabels = off.reduce(into: Set<String>()) { $0.formUnion(featuresByID[$1]?.labels ?? []) }

        let candidates = disabledLabels
            .subtracting(enabledLabels)
            .subtracting(request.keepLabels)
            .filter { !isExcluded($0) }

        let desired: Set<String>
        let missing: Set<String>
        if let availableLabels {
            desired = candidates.intersection(availableLabels)
            missing = candidates.subtracting(availableLabels)
        } else {
            desired = Set(candidates)
            missing = []
        }

        return SimulatorProfileResolution(
            desiredDisabledLabels: desired.sorted(),
            enabledFeatures: on.sorted(),
            disabledFeatures: off.sorted(),
            featuresForcedOnByDependency: forcedOn.sorted(),
            missingInRuntime: missing.sorted(),
            unknownFeatures: unknown.sorted()
        )
    }
}

public extension SimulatorFeatureCatalog {
    /// The catalog shipped with this build.
    ///
    /// Resource, not a Swift literal, so the label sets stay diffable and auditable against the
    /// study that produced them. A build whose resource bundle did not travel fails here, and the
    /// caller degrades the device to stock instead of trapping.
    static func bundled() throws -> SimulatorFeatureCatalog {
        guard let url = Bundle.module.url(forResource: "catalog-v1", withExtension: "json") else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Simulator feature catalog is missing from this build.",
                details: [.init(key: "resource", value: "catalog-v1.json")]
            )
        }
        return try decode(Data(contentsOf: url))
    }

    static func decode(_ data: Data) throws -> SimulatorFeatureCatalog {
        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: data)
        } catch {
            throw TrailError(
                code: .internal,
                message: "The Simulator feature catalog could not be read.",
                details: [.init(key: "cause", value: String(describing: error))]
            )
        }

        return SimulatorFeatureCatalog(
            version: document.version,
            blockedRuntimeBuilds: Set(document.blockedRuntimeBuilds),
            features: document.features,
            forbiddenLabels: Set(document.forbiddenLabels),
            forbiddenLabelPrefixes: document.forbiddenLabelPrefixes,
            outOfCatalogLabels: Set(document.outOfCatalogLabels),
            outOfCatalogLabelPrefixes: document.outOfCatalogLabelPrefixes
        )
    }

    private struct Document: Decodable {
        let version: Int
        let blockedRuntimeBuilds: [String]
        let features: [SimulatorFeature]
        let forbiddenLabels: [String]
        let forbiddenLabelPrefixes: [String]
        let outOfCatalogLabels: [String]
        let outOfCatalogLabelPrefixes: [String]

        private enum CodingKeys: String, CodingKey {
            case version
            case blockedRuntimeBuilds
            case features
            case forbiddenLabels
            case forbiddenLabelPrefixes
            case outOfCatalogLabels
            case outOfCatalogLabelPrefixes
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            blockedRuntimeBuilds = try container.decode([String].self, forKey: .blockedRuntimeBuilds)
            features = try container.decode([SimulatorFeature].self, forKey: .features)
            forbiddenLabels = try container.decode([String].self, forKey: .forbiddenLabels)
            forbiddenLabelPrefixes = try container
                .decodeIfPresent([String].self, forKey: .forbiddenLabelPrefixes) ?? []
            outOfCatalogLabels = try container.decode([String].self, forKey: .outOfCatalogLabels)
            outOfCatalogLabelPrefixes = try container
                .decodeIfPresent([String].self, forKey: .outOfCatalogLabelPrefixes) ?? []
        }
    }
}
