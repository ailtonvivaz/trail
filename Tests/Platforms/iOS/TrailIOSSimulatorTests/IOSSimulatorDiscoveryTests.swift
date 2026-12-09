import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct IOSSimulatorDiscoveryTests {
    private let parser = IOSSimulatorDiscoveryParser()

    @Test("Discovery keeps available iOS simulators and orders them deterministically")
    func filtersAndSorts() throws {
        let fixture = Data(
            #"""
            {
              "devices": {
                "com.apple.CoreSimulator.SimRuntime.tvOS-18-0": [
                  {
                    "udid": "TV",
                    "name": "Apple TV",
                    "state": "Booted",
                    "isAvailable": true,
                    "lastBootedAt": "2026-07-30T10:00:00Z"
                  }
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-18-4": [
                  {
                    "udid": "Z",
                    "name": "iPhone Z",
                    "state": "Shutdown",
                    "isAvailable": true,
                    "lastBootedAt": "2026-07-29T10:00:00Z"
                  },
                  {
                    "udid": "UNAVAILABLE",
                    "name": "iPhone B",
                    "state": "Shutdown",
                    "isAvailable": false
                  }
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
                  {
                    "udid": "A",
                    "name": "iPhone A",
                    "state": "Booted",
                    "isAvailable": true,
                    "lastBootedAt": "2026-07-30T10:00:00Z",
                    "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"
                  }
                ]
              }
            }
            """#.utf8
        )

        let devices = try parser.parse(fixture, observedMonotonicNanoseconds: 42)

        #expect(devices.map(\.deviceID.nativeIdentifier) == ["A", "Z"])
        let started = try #require(devices.first)
        #expect(started.platform == .iOS)
        #expect(started.environment == .simulator)
        #expect(started.runtime == "com.apple.CoreSimulator.SimRuntime.iOS-18-5")
        #expect(started.hardwareModel == "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo")
        #expect(devices.last?.hardwareModel == nil)
        #expect(started.observedState == .started)
        #expect(started.sessionReadiness == .notProbed)
        #expect(started.observedMonotonicNanoseconds == 42)
        #expect(
            started.bootIdentity
                == "simctl-boot:43:com.apple.CoreSimulator.SimRuntime.iOS-18-5:20:2026-07-30T10:00:00Z"
        )

        let stopped = try #require(devices.last)
        #expect(stopped.observedState == .stopped)
        #expect(stopped.bootIdentity == nil)
    }

    @Test("Every simctl lifecycle state maps without treating readiness as device state")
    func stateMapping() throws {
        let fixture = Data(
            #"""
            {
              "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-19-0": [
                  { "udid": "booted", "name": "1", "state": "Booted", "isAvailable": true, "lastBootedAt": "boot-1" },
                  { "udid": "shutdown", "name": "2", "state": "Shutdown", "isAvailable": true, "lastBootedAt": "old-boot" },
                  { "udid": "creating", "name": "3", "state": "Creating", "isAvailable": true },
                  { "udid": "booting", "name": "4", "state": "Booting", "isAvailable": true, "lastBootedAt": "old-boot" },
                  { "udid": "shutting-down", "name": "5", "state": "Shutting Down", "isAvailable": true },
                  { "udid": "unavailable-state", "name": "6", "state": "Unavailable", "isAvailable": true },
                  { "udid": "future", "name": "7", "state": "A Future State", "isAvailable": true },
                  { "udid": "missing", "name": "8", "isAvailable": true }
                ]
              }
            }
            """#.utf8
        )

        let devices = try parser.parse(fixture, observedMonotonicNanoseconds: 7)
        let byID = Dictionary(
            uniqueKeysWithValues: devices.map { ($0.deviceID.nativeIdentifier, $0) }
        )

        #expect(byID["booted"]?.observedState == .started)
        #expect(byID["shutdown"]?.observedState == .stopped)
        #expect(byID["creating"]?.observedState == .transitioning)
        #expect(byID["booting"]?.observedState == .transitioning)
        #expect(byID["shutting-down"]?.observedState == .transitioning)
        #expect(byID["unavailable-state"]?.observedState == .unavailable)
        #expect(byID["future"]?.observedState == .unknown)
        #expect(byID["missing"]?.observedState == .unknown)
        #expect(byID["booting"]?.bootIdentity == nil)
        #expect(devices.allSatisfy { $0.sessionReadiness == .notProbed })
    }

    @Test("Boot identity is stable and changes with either runtime or last boot")
    func bootIdentityComposition() throws {
        func fixture(runtime: String, lastBootedAt: String) -> Data {
            Data(
                """
                {
                  "devices": {
                    "\(runtime)": [
                      {
                        "udid": "A",
                        "name": "iPhone",
                        "state": "Booted",
                        "isAvailable": true,
                        "lastBootedAt": "\(lastBootedAt)"
                      }
                    ]
                  }
                }
                """.utf8
            )
        }

        let runtimeA = "com.apple.CoreSimulator.SimRuntime.iOS-18-5"
        let runtimeB = "com.apple.CoreSimulator.SimRuntime.iOS-18-6"
        let first = try #require(
            parser.parse(
                fixture(runtime: runtimeA, lastBootedAt: "boot-a"),
                observedMonotonicNanoseconds: 1
            ).first
        )
        let repeated = try #require(
            parser.parse(
                fixture(runtime: runtimeA, lastBootedAt: "boot-a"),
                observedMonotonicNanoseconds: 2
            ).first
        )
        let rebooted = try #require(
            parser.parse(
                fixture(runtime: runtimeA, lastBootedAt: "boot-b"),
                observedMonotonicNanoseconds: 3
            ).first
        )
        let changedRuntime = try #require(
            parser.parse(
                fixture(runtime: runtimeB, lastBootedAt: "boot-a"),
                observedMonotonicNanoseconds: 4
            ).first
        )

        #expect(first.bootIdentity == repeated.bootIdentity)
        #expect(first.bootIdentity != rebooted.bootIdentity)
        #expect(first.bootIdentity != changedRuntime.bootIdentity)
    }

    @Test("A booted Simulator remains discoverable when simctl omits lastBootedAt")
    func bootedWithoutLastBootedAt() throws {
        let fixture = Data(
            #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"udid":"A","name":"iPhone","state":"Booted","isAvailable":true}]}}"#.utf8
        )

        let device = try #require(
            parser.parse(fixture, observedMonotonicNanoseconds: 1).first
        )

        #expect(device.observedState == .started)
        #expect(device.bootIdentity == nil)
    }

    @Test("Legacy availability fields are respected and a missing name falls back to UDID")
    func legacyAvailability() throws {
        let fixture = Data(
            #"""
            {
              "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-18-0": [
                  { "udid": "AVAILABLE", "state": "Shutdown", "availability": "(available)" },
                  { "udid": "NO-RUNTIME", "name": "No runtime", "state": "Shutdown", "availability": "(unavailable, runtime profile not found)" },
                  { "udid": "ERROR", "name": "Error", "state": "Shutdown", "availabilityError": "runtime profile not found" }
                ]
              }
            }
            """#.utf8
        )

        let devices = try parser.parse(fixture, observedMonotonicNanoseconds: 1)

        #expect(devices.map(\.deviceID.nativeIdentifier) == ["AVAILABLE"])
        #expect(devices.first?.name == "AVAILABLE")
    }

    @Test("Missing devices produces an empty deterministic result")
    func missingDevices() throws {
        let devices = try parser.parse(Data(#"{"version": 1}"#.utf8), observedMonotonicNanoseconds: 1)
        #expect(devices.isEmpty)
    }

    @Test("Malformed simctl output fails with a typed retryable transport error")
    func malformedOutput() {
        do {
            _ = try parser.parse(Data("not-json".utf8), observedMonotonicNanoseconds: 1)
            Issue.record("Expected malformed discovery output to fail")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(error.retryable)
            #expect(error.details == [
                TrailErrorDetail(
                    key: "source",
                    value: "xcrun simctl list devices --json"
                )
            ])
        } catch {
            Issue.record("Expected TrailError, got \(error)")
        }
    }

    @Test("Device type names come by identifier; types without a name are skipped")
    func deviceTypeNames() throws {
        let fixture = Data(
            #"""
            {
              "devicetypes": [
                {
                  "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
                  "name": "iPhone 17 Pro",
                  "modelIdentifier": "iPhone18,1",
                  "bundlePath": "/x/iPhone 17 Pro.simdevicetype"
                },
                { "identifier": "com.apple.CoreSimulator.SimDeviceType.Unnamed", "name": "  " },
                { "identifier": "com.apple.CoreSimulator.SimDeviceType.NoName" }
              ]
            }
            """#.utf8
        )
        #expect(try IOSSimulatorDeviceTypeNames.parse(fixture) == [
            "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro": "iPhone 17 Pro",
        ])
    }
}
