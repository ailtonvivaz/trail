#!/usr/bin/env swift
//
// Dumps the raw AXPTranslator accessibility tree of a booted iOS Simulator, trait mask included,
// so the same screen can be compared across macOS versions.
//
// Why this exists, standalone: Trail's trait table
// (`Apps/TrailDesktop/Sources/Models/DesktopIOSAccessibilityTraitTable.swift`) names the bit
// positions of the trait mask AXPTranslator returns. The mask is UIKit's, measured inside the app
// on iOS 26.2, read on a macOS 26 host. `AccessibilityPlatformTranslation.framework` is part of the OPERATING SYSTEM, not of
// Xcode, so a different macOS can use a different bit space — and nothing would say so: the
// inspector would simply print the wrong role. The only way to know is to read the same screen on
// both hosts and diff.
//
// It is a loose script on purpose. Trail itself needs Xcode 27's SwiftPM to build
// (`swift-tools-version: 6.4`), so a colleague on macOS 26 with only Xcode 26 cannot build Trail
// at all. This file needs nothing but a Swift compiler and a booted simulator.
//
// Usage:
//     swift ax-traits-probe.swift [--udid <UDID>] [--out <file.json>]
//
//   1. Boot a simulator and put a screen with a known mix of controls in front (Settings works:
//      it has a navigation bar, a search field, switches, headers and plain rows).
//   2. Run it. With no --udid it takes the only booted simulator.
//   3. Send back the JSON. It carries the host's macOS build and the framework's own version, so
//      the comparison is anchored.
//
// It only reads. It boots nothing, installs nothing and changes no setting.

import Darwin
import Foundation

// MARK: - Options

struct Options {
    var udid: String?
    var output: URL?
}

func parseOptions() -> Options {
    var options = Options()
    var arguments = Array(CommandLine.arguments.dropFirst())
    while let argument = arguments.first {
        arguments.removeFirst()
        switch argument {
        case "--udid":
            options.udid = arguments.first
            if !arguments.isEmpty { arguments.removeFirst() }
        case "--out":
            options.output = arguments.first.map { URL(fileURLWithPath: $0) }
            if !arguments.isEmpty { arguments.removeFirst() }
        case "-h", "--help":
            print("usage: swift ax-traits-probe.swift [--udid <UDID>] [--out <file.json>]")
            exit(0)
        default:
            FileHandle.standardError.write(Data("unknown argument: \(argument)\n".utf8))
            exit(2)
        }
    }
    return options
}

struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - Host facts

func runTool(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw ProbeError("\(executable) \(arguments.joined(separator: " ")) failed")
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

let accessibilityFrameworkPath =
    "/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework"

func propertyList(at path: String) -> [String: Any]? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
}

// MARK: - Framework loading

func loadFrameworks(developerDirectory: String) throws {
    let coreSimulator =
        "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"
    guard dlopen(coreSimulator, RTLD_NOW | RTLD_GLOBAL) != nil else {
        throw ProbeError("could not load CoreSimulator: \(String(cString: dlerror()))")
    }
    let accessibility = "\(accessibilityFrameworkPath)/AccessibilityPlatformTranslation"
    guard dlopen(accessibility, RTLD_NOW | RTLD_GLOBAL) != nil else {
        throw ProbeError(
            "could not load AccessibilityPlatformTranslation: \(String(cString: dlerror()))"
        )
    }
    _ = developerDirectory
}

// MARK: - The bridge token delegate
//
// AXPTranslator talks to the guest through a delegate the host installs: it hands us a request
// and we forward it to the simulator device, synchronously. This is the smallest delegate that
// answers, lifted from Trail's own bridge.

final class TranslationDelegate: NSObject {
    typealias ResponseBlock = @convention(block) (AnyObject) -> AnyObject
    typealias CompletionBlock = @convention(block) (AnyObject?) -> Void

    private let lock = NSLock()
    private var devicesByToken: [String: NSObject] = [:]
    private let callbackQueue = DispatchQueue(label: "trail.ax-traits-probe.callback")

    func register(token: String, device: NSObject) {
        lock.lock(); defer { lock.unlock() }
        devicesByToken[token] = device
    }

    @objc(accessibilityTranslationDelegateBridgeCallbackWithToken:)
    func bridgeCallback(token: String) -> AnyObject {
        lock.lock()
        let device = devicesByToken[token]
        lock.unlock()
        let queue = callbackQueue
        let block: ResponseBlock = { request in
            guard let device else { return Self.emptyResponse() }
            let selector = NSSelectorFromString(
                "sendAccessibilityRequestAsync:completionQueue:completionHandler:"
            )
            guard let implementation = class_getMethodImplementation(
                type(of: device),
                selector
            ) else { return Self.emptyResponse() }
            typealias SendFn = @convention(c) (
                AnyObject, Selector, AnyObject, DispatchQueue, CompletionBlock
            ) -> Void
            let send = unsafeBitCast(implementation, to: SendFn.self)
            let group = DispatchGroup()
            group.enter()
            let responseLock = NSLock()
            var response: AnyObject?
            let completion: CompletionBlock = { value in
                responseLock.lock(); response = value; responseLock.unlock()
                group.leave()
            }
            send(device, selector, request, queue, completion)
            _ = group.wait(timeout: .now() + 10)
            responseLock.lock(); defer { responseLock.unlock() }
            return response ?? Self.emptyResponse()
        }
        return block as AnyObject
    }

    @objc(accessibilityTranslationConvertPlatformFrameToSystem:withToken:)
    func convertPlatformFrame(_ rect: CGRect, withToken _: String) -> CGRect { rect }

    @objc(accessibilityTranslationRootParentWithToken:)
    func rootParent(withToken _: String) -> AnyObject? { nil }

    private static func emptyResponse() -> AnyObject {
        guard let responseClass = NSClassFromString("AXPTranslatorResponse"),
              let metaclass = object_getClass(responseClass),
              let implementation = class_getMethodImplementation(
                  metaclass,
                  NSSelectorFromString("emptyResponse")
              )
        else { return NSObject() }
        typealias EmptyFn = @convention(c) (AnyClass, Selector) -> AnyObject?
        return unsafeBitCast(implementation, to: EmptyFn.self)(
            responseClass,
            NSSelectorFromString("emptyResponse")
        ) ?? NSObject()
    }
}

// MARK: - CoreSimulator

func bootedDevice(udid: String?, developerDirectory: String) throws -> (NSObject, String) {
    guard let contextClass = NSClassFromString("SimServiceContext"),
          let metaclass = object_getClass(contextClass),
          let sharedImplementation = class_getMethodImplementation(
              metaclass,
              NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
          )
    else { throw ProbeError("CoreSimulator did not expose SimServiceContext") }
    typealias SharedFn = @convention(c) (
        AnyClass, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>
    ) -> AnyObject?
    var error: NSError?
    guard let context = unsafeBitCast(sharedImplementation, to: SharedFn.self)(
        contextClass,
        NSSelectorFromString("sharedServiceContextForDeveloperDir:error:"),
        developerDirectory as NSString,
        &error
    ) as? NSObject else {
        throw ProbeError("could not resolve the CoreSimulator context: \(error?.description ?? "")")
    }
    guard let setImplementation = class_getMethodImplementation(
        type(of: context),
        NSSelectorFromString("defaultDeviceSetWithError:")
    ) else { throw ProbeError("CoreSimulator did not expose the default device set") }
    typealias SetFn = @convention(c) (
        AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>
    ) -> AnyObject?
    guard let deviceSet = unsafeBitCast(setImplementation, to: SetFn.self)(
        context,
        NSSelectorFromString("defaultDeviceSetWithError:"),
        &error
    ) as? NSObject else {
        throw ProbeError("could not resolve the device set: \(error?.description ?? "")")
    }
    let devices = (deviceSet.value(forKey: "devices") as? [NSObject])
        ?? (deviceSet.value(forKey: "availableDevices") as? [NSObject])
        ?? []
    func identifier(_ device: NSObject) -> String? {
        (device.value(forKey: "UDID") as? NSUUID)?.uuidString
            ?? (device.value(forKey: "UDID") as? UUID)?.uuidString
    }
    let booted = devices.filter { ($0.value(forKey: "state") as? NSNumber)?.uintValue == 3 }
    if let udid {
        guard let device = booted.first(where: {
            identifier($0)?.caseInsensitiveCompare(udid) == .orderedSame
        }) else { throw ProbeError("no booted simulator with UDID \(udid)") }
        return (device, identifier(device) ?? udid)
    }
    guard booted.count == 1, let device = booted.first else {
        let names = booted.compactMap { $0.value(forKey: "name") as? String }
        throw ProbeError(
            booted.isEmpty
                ? "no booted simulator; boot one first"
                : "\(booted.count) booted simulators (\(names.joined(separator: ", "))): pass --udid"
        )
    }
    return (device, identifier(device) ?? "")
}

// MARK: - AXPTranslator

func sharedTranslator(delegate: TranslationDelegate) throws -> NSObject {
    guard let translatorClass = NSClassFromString("AXPTranslator"),
          let metaclass = object_getClass(translatorClass),
          let implementation = class_getMethodImplementation(
              metaclass,
              NSSelectorFromString("sharedInstance")
          )
    else { throw ProbeError("AccessibilityPlatformTranslation did not expose AXPTranslator") }
    typealias SharedFn = @convention(c) (AnyClass, Selector) -> AnyObject?
    guard let translator = unsafeBitCast(implementation, to: SharedFn.self)(
        translatorClass,
        NSSelectorFromString("sharedInstance")
    ) as? NSObject else { throw ProbeError("AXPTranslator has no shared instance") }
    let delegateSelector = NSSelectorFromString("setBridgeTokenDelegate:")
    guard translator.responds(to: delegateSelector) else {
        throw ProbeError("AXPTranslator does not take a bridge token delegate on this host")
    }
    translator.perform(delegateSelector, with: delegate)
    return translator
}

func setBridgeToken(_ token: String, on object: NSObject) {
    let selector = NSSelectorFromString("setBridgeDelegateToken:")
    guard object.responds(to: selector) else { return }
    object.perform(selector, with: token as NSString)
}

func bindTranslation(of element: NSObject, token: String) {
    let selector = NSSelectorFromString("translation")
    guard element.responds(to: selector),
          let translation = element.perform(selector)?.takeUnretainedValue() as? NSObject
    else { return }
    setBridgeToken(token, on: translation)
}

func frontmostElement(translator: NSObject, token: String) throws -> NSObject {
    let frontmost = NSSelectorFromString("frontmostApplicationWithDisplayId:bridgeDelegateToken:")
    guard let implementation = class_getMethodImplementation(type(of: translator), frontmost)
    else { throw ProbeError("AXPTranslator does not expose a frontmost application") }
    typealias Fn = @convention(c) (AnyObject, Selector, UInt32, AnyObject) -> AnyObject?
    guard let translation = unsafeBitCast(implementation, to: Fn.self)(
        translator,
        frontmost,
        0,
        token as NSString
    ) as? NSObject else {
        throw ProbeError("the simulator has no frontmost accessibility application")
    }
    setBridgeToken(token, on: translation)
    let platform = NSSelectorFromString("macPlatformElementFromTranslation:")
    guard translator.responds(to: platform),
          let element = translator.perform(platform, with: translation)?
              .takeUnretainedValue() as? NSObject
    else { throw ProbeError("AXPTranslator returned no platform element for the root") }
    bindTranslation(of: element, token: token)
    return element
}

let readAttributes = [
    "AXRole", "AXSubrole", "AXDescription", "AXIdentifier", "AXRoleDescription",
    "AXEnabled", "AXSelected", "AXTraits", "AXChildren",
]

func attributes(of element: NSObject) -> [String: Any] {
    let selector = NSSelectorFromString("accessibilityMultipleAttributes:")
    guard element.responds(to: selector),
          let dictionary = element.perform(selector, with: readAttributes as NSArray)?
              .takeUnretainedValue() as? NSDictionary
    else { return [:] }
    var result: [String: Any] = [:]
    for name in readAttributes where !(dictionary[name] is NSNull) {
        if let value = dictionary[name] { result[name] = value }
    }
    return result
}

// MARK: - Walk

struct Node: Codable {
    let index: Int
    let parent: Int?
    let depth: Int
    let role: String?
    let subrole: String?
    let roleDescription: String?
    let label: String?
    let identifier: String?
    let enabled: Bool?
    let selected: Bool?
    let traits: String?
    let traitBits: [Int]?
}

let nodeBudget = 1200
var nodes: [Node] = []
var visited = Set<ObjectIdentifier>()

func setBits(of mask: UInt64) -> [Int] {
    (0 ..< UInt64.bitWidth).filter { mask & (UInt64(1) << $0) != 0 }
}

func walk(_ element: NSObject, token: String, depth: Int, parent: Int?) {
    guard nodes.count < nodeBudget, visited.insert(ObjectIdentifier(element)).inserted else {
        return
    }
    bindTranslation(of: element, token: token)
    let read = attributes(of: element)
    let mask = (read["AXTraits"] as? NSNumber)?.uint64Value
    let index = nodes.count
    nodes.append(Node(
        index: index,
        parent: parent,
        depth: depth,
        role: read["AXRole"] as? String,
        subrole: read["AXSubrole"] as? String,
        roleDescription: read["AXRoleDescription"] as? String,
        label: read["AXDescription"] as? String,
        identifier: read["AXIdentifier"] as? String,
        enabled: (read["AXEnabled"] as? NSNumber)?.boolValue,
        selected: (read["AXSelected"] as? NSNumber)?.boolValue,
        traits: mask.map(String.init),
        traitBits: mask.map(setBits(of:))
    ))
    for child in (read["AXChildren"] as? [NSObject]) ?? [] {
        walk(child, token: token, depth: depth + 1, parent: index)
    }
}

// MARK: - Report

struct Report: Codable {
    let schemaVersion: Int
    let capturedAt: String
    let macOSVersion: String
    let macOSBuild: String
    let accessibilityFrameworkVersion: String?
    let developerDirectory: String
    let xcodeVersion: String?
    let deviceUDID: String
    let deviceName: String?
    let runtime: String?
    let nodeCount: Int
    let nodes: [Node]
}

do {
    let options = parseOptions()
    let developerDirectory = try runTool("/usr/bin/xcode-select", ["-p"])
    try loadFrameworks(developerDirectory: developerDirectory)

    let (device, udid) = try bootedDevice(udid: options.udid, developerDirectory: developerDirectory)
    let delegate = TranslationDelegate()
    let translator = try sharedTranslator(delegate: delegate)
    let token = UUID().uuidString.lowercased()
    delegate.register(token: token, device: device)
    let root = try frontmostElement(translator: translator, token: token)
    walk(root, token: token, depth: 0, parent: nil)
    guard !nodes.isEmpty else { throw ProbeError("the accessibility tree came back empty") }

    let version = ProcessInfo.processInfo.operatingSystemVersion
    let xcodeVersion = propertyList(
        at: (developerDirectory as NSString).deletingLastPathComponent + "/version.plist"
    )?["CFBundleShortVersionString"] as? String
    let report = Report(
        schemaVersion: 1,
        capturedAt: ISO8601DateFormatter().string(from: Date()),
        macOSVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
        macOSBuild: (try? runTool("/usr/bin/sw_vers", ["-buildVersion"])) ?? "",
        accessibilityFrameworkVersion: propertyList(
            at: "\(accessibilityFrameworkPath)/Resources/Info.plist"
        )?["CFBundleVersion"] as? String,
        developerDirectory: developerDirectory,
        xcodeVersion: xcodeVersion,
        deviceUDID: udid,
        deviceName: device.value(forKey: "name") as? String,
        runtime: (device.value(forKey: "runtime") as? NSObject)?
            .value(forKey: "name") as? String,
        nodeCount: nodes.count,
        nodes: nodes
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(report)
    if let output = options.output {
        try data.write(to: output)
        print("wrote \(nodes.count) nodes to \(output.path)")
    } else {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
} catch {
    FileHandle.standardError.write(Data("ax-traits-probe: \(error)\n".utf8))
    exit(1)
}
