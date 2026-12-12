import Testing
import TrailAndroidEmulator
import TrailAndroidShared
import TrailRuntime
import TrailTools

@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared

@Suite("Android Emulator Network Tools")
struct AndroidNetworkCoordinatorTests {
    @Test("Configure uses the Android global proxy and reports the API-specific mechanism")
    func configuresGlobalProxy() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33)
        let coordinator = fixture.coordinator(executor: executor)

        let result = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                host: "10.0.2.2",
                port: 8888,
                trafficID: "traffic-global",
            ),
        )

        #expect(result.proxy == "10.0.2.2:8888")
        #expect(result.mechanism == "android-system-ca")
        #expect(result.caInstalled == false)
        #expect(result.requiresRelaunch)
        #expect(await executor.proxy == "10.0.2.2:8888")
        #expect(
            await executor.commands.contains {
                $0.arguments.suffix(6) == [
                    "shell", "settings", "put", "global", "http_proxy", "10.0.2.2:8888",
                ]
            },
        )
    }

    @Test("API 23 preserves the Android user-CA hot-toggle contract")
    func legacyAndroidMechanism() async throws {
        let fixture = try NetworkTestFixture()
        let coordinator = fixture.coordinator(executor: NetworkFakeExecutor(apiLevel: 23))

        let result = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(trafficID: "traffic-api-23"),
        )

        #expect(result.mechanism == "android-user-ca")
        #expect(result.requiresRelaunch == false)
    }

    @Test("CA requests reject Google Play images before mutation")
    func rejectsGooglePlayImageForCA() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(
            apiLevel: 33,
            imageFlavor: "sdk_gphone64_arm64 Google Play",
        )
        let coordinator = fixture.coordinator(executor: executor)

        do {
            _ = try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    caCertificatePath: "/tmp/trail-ca.pem",
                    trafficID: "traffic-play-ca",
                ),
            )
            Issue.record("Expected Google Play image rejection")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains { $0.key == "imageFlavor" })
        }

        #expect(await executor.proxy == nil)
        #expect(
            await executor.commands.allSatisfy {
                !$0.arguments.contains("put") && !$0.arguments.contains("delete")
                    && !$0.arguments.contains("root")
            },
        )
    }

    @Test("Proxy-only configuration works on a non-root Google Play image")
    func configuresProxyOnlyOnGooglePlayImage() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(
            apiLevel: 33,
            imageFlavor: "sdk_gphone64_arm64 Google Play",
            rootEffective: false,
        )
        let coordinator = fixture.coordinator(executor: executor)

        let result = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                host: "10.0.2.2",
                port: 8080,
                trafficID: "traffic-play-proxy-only",
            ),
        )

        #expect(result.proxy == "10.0.2.2:8080")
        #expect(result.caInstalled == false)
        #expect(await executor.proxy == "10.0.2.2:8080")
        #expect(
            await executor.commands.allSatisfy {
                !$0.arguments.contains("root") && !$0.arguments.contains("ro.build.flavor")
            },
        )
    }

    @Test("CA provisioning binds the system store globally and in zygote namespaces")
    func provisionsSystemCA() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33, zygotePIDs: ["101", "102"])
        let coordinator = fixture.coordinator(executor: executor)

        let result = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                caCertificatePath: "/tmp/trail-ca.pem",
                trafficID: "traffic-ca",
            ),
        )

        #expect(result.caInstalled)
        #expect(await executor.caMountedGlobally)
        #expect(await executor.caNamespacePIDs == Set(["101", "102"]))
        #expect(
            await executor.commands.contains {
                $0.arguments.contains("push")
                    && $0.arguments.contains("/data/local/tmp/trail-cacerts/abc12345.0")
            },
        )
        #expect(
            await executor.shellScripts.contains {
                $0.contains("/system/etc/security/cacerts") && $0.contains("mount -o bind")
            },
        )
    }

    @Test("CA filename uses OpenSSL's legacy Android subject hash")
    func computesAndroidCertificateFileName() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(
            apiLevel: 33,
            zygotePIDs: ["151"],
            openSSLHash: "deadbeef",
        )
        let coordinator = AndroidNetworkCoordinator(
            adbPath: "/sdk/platform-tools/adb",
            commandExecutor: executor,
            timeoutNanoseconds: 456_789,
        )

        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                caCertificatePath: "/tmp/trail-ca.pem",
                trafficID: "traffic-hash",
            ),
        )

        let commands = await executor.commands
        let command = try #require(commands.first { $0.executable == "openssl" })
        #expect(command.executable == "openssl")
        #expect(
            command.arguments == [
                "x509", "-inform", "PEM", "-subject_hash_old", "-in",
                "/tmp/trail-ca.pem", "-noout",
            ])
        #expect(
            commands.contains {
                $0.arguments.contains("/data/local/tmp/trail-cacerts/deadbeef.0")
            },
        )
    }

    @Test("CA provisioning reports typed unavailability when ADB root is ineffective")
    func rejectsImageWithoutEffectiveADBRoot() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33, rootEffective: false)
        let coordinator = fixture.coordinator(executor: executor)

        do {
            _ = try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    caCertificatePath: "/tmp/trail-ca.pem",
                    trafficID: "traffic-no-root",
                ),
            )
            Issue.record("Expected effective ADB root rejection")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(
                error.details.contains {
                    $0.key == "requiredImage" && $0.value == "google_apis/userdebug"
                },
            )
        }

        #expect(await executor.proxy == nil)
    }

    @Test("CA provisioning remains retryably unavailable until a zygote namespace exists")
    func rejectsMissingZygoteNamespace() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33)
        let coordinator = fixture.coordinator(executor: executor)

        do {
            _ = try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    caCertificatePath: "/tmp/trail-ca.pem",
                    trafficID: "traffic-no-zygote",
                ),
            )
            Issue.record("Expected a live zygote namespace to be required")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
            #expect(error.retryable)
        }

        #expect(await executor.caMountedGlobally == false)
        #expect(await executor.proxy == nil)
    }

    @Test("ADB shell quotes the complete sh -c payload as one remote script")
    func framesRemoteShellScript() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33, zygotePIDs: ["181"])
        let coordinator = fixture.coordinator(executor: executor)

        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                caCertificatePath: "/tmp/trail-ca.pem",
                trafficID: "traffic-shell-framing",
            ),
        )
        let command = try #require(await executor.commands.first {
            $0.arguments.last?.contains("pidof zygote zygote64") == true
        })

        #expect(
            command.arguments.suffix(4) == [
                "shell", "sh", "-c", "'pidof zygote zygote64 2>/dev/null || true'",
            ],
        )
    }

    @Test("API 34 uses the Conscrypt APEX and can hot-prove an already running app")
    func provisionsConscryptAndRunningAppNamespace() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(
            apiLevel: 34,
            zygotePIDs: ["201"],
            applicationPIDs: ["301"],
        )
        let coordinator = fixture.coordinator(executor: executor)

        let result = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                caCertificatePath: "/tmp/trail-ca.pem",
                trafficID: "traffic-apex",
            ),
        )

        #expect(result.mechanism == "android-apex-nsenter")
        #expect(result.requiresRelaunch == false)
        #expect(await executor.caNamespacePIDs.contains("301"))
        #expect(
            await executor.shellScripts.contains {
                $0.contains("/proc/301/ns/mnt")
                    && $0.contains("/apex/com.android.conscrypt/cacerts")
            },
        )
    }

    @Test("An already visible CA store is reused without another bind mount")
    func reusesVisibleCAStore() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(
            apiLevel: 30,
            zygotePIDs: ["401"],
            caMountedGlobally: true,
            caNamespacePIDs: ["401"],
        )
        let coordinator = fixture.coordinator(executor: executor)

        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                caCertificatePath: "/tmp/trail-ca.pem",
                trafficID: "traffic-existing-ca",
            ),
        )

        #expect(
            await executor.commands.allSatisfy {
                !$0.arguments.contains("push")
            },
        )
        #expect(
            await executor.shellScripts.allSatisfy {
                !$0.contains("mount -o bind")
            },
        )
    }

    @Test("Configure failure rolls proxy and newly installed CA back")
    func configureRollsBackNativeState() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(
            apiLevel: 33,
            initialProxy: "previous.proxy:7777",
            zygotePIDs: ["501"],
            failOnceContaining: "settings put global http_proxy 10.0.2.2:8888",
        )
        let coordinator = fixture.coordinator(executor: executor)

        do {
            _ = try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    host: "10.0.2.2",
                    port: 8888,
                    caCertificatePath: "/tmp/trail-ca.pem",
                    trafficID: "traffic-rollback",
                ),
            )
            Issue.record("Expected proxy mutation failure")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(error.retryable)
        }

        #expect(await executor.proxy == "previous.proxy:7777")
        #expect(await executor.caMountedGlobally == false)
        #expect(await executor.caNamespacePIDs.isEmpty)
        #expect(
            await executor.shellScripts.contains {
                $0.contains("umount '/system/etc/security/cacerts'")
            },
        )
    }

    @Test("Cancellation rolls proxy and uncommitted CA mounts back outside the cancelled task")
    func cancellationRollsBackProxyAndCA() async throws {
        let fixture = try NetworkTestFixture()
        let entered = NetworkTestLatch()
        let executor = NetworkFakeExecutor(
            apiLevel: 33,
            initialProxy: "previous.proxy:7777",
            zygotePIDs: ["521"],
            suspendAfterProxyValue: "10.0.2.2:9999",
            suspensionEntered: entered,
        )
        let coordinator = fixture.coordinator(executor: executor)
        let task = Task {
            try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    host: "10.0.2.2",
                    port: 9999,
                    caCertificatePath: "/tmp/trail-ca.pem",
                    trafficID: "traffic-cancel",
                ),
            )
        }

        await entered.wait()
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(await executor.proxy == "previous.proxy:7777")
        #expect(await executor.caMountedGlobally == false)
        #expect(await executor.caNamespacePIDs.isEmpty)
    }

    @Test("Queued and reserved cancellations hand the transaction to the next operation")
    func cancelledParticipantsCannotStrandTransactionQueue() async throws {
        let fixture = try NetworkTestFixture()
        let entered = NetworkTestLatch()
        let executor = NetworkFakeExecutor(
            apiLevel: 33,
            suspendAfterProxyValue: "10.0.2.2:9999",
            suspensionEntered: entered,
        )
        let coordinator = fixture.coordinator(executor: executor)
        let holder = Task {
            try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    host: "10.0.2.2",
                    port: 9999,
                    trafficID: "traffic-transaction-holder",
                ),
            )
        }
        await entered.wait()

        let reservedWaiter = Task {
            try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    host: "10.0.2.2",
                    port: 9999,
                    trafficID: "traffic-transaction-cancelled",
                ),
            )
        }
        try await waitForTransactionQueueDepth(
            1,
            coordinator: coordinator,
            deviceID: fixture.instance.deviceID,
        )
        let queuedCancellation = Task {
            try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    host: "10.0.2.2",
                    port: 9001,
                    trafficID: "traffic-transaction-queued-cancellation",
                ),
            )
        }
        try await waitForTransactionQueueDepth(
            2,
            coordinator: coordinator,
            deviceID: fixture.instance.deviceID,
        )
        let succeedingWaiter = Task {
            try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    host: "10.0.2.2",
                    port: 9002,
                    trafficID: "traffic-transaction-success",
                ),
            )
        }
        try await waitForTransactionQueueDepth(
            3,
            coordinator: coordinator,
            deviceID: fixture.instance.deviceID,
        )

        queuedCancellation.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await queuedCancellation.value
        }
        try await waitForTransactionQueueDepth(
            2,
            coordinator: coordinator,
            deviceID: fixture.instance.deviceID,
        )

        holder.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await holder.value
        }
        try await waitForTransactionQueueDepth(
            1,
            coordinator: coordinator,
            deviceID: fixture.instance.deviceID,
        )
        reservedWaiter.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await reservedWaiter.value
        }

        let result = try await succeedingWaiter.value
        #expect(result.proxy == "10.0.2.2:9002")
    }

    @Test("Configure never restores the old boot snapshot after the boot fence changes")
    func configureSkipsRollbackOnChangedBoot() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(
            apiLevel: 33,
            initialProxy: "previous.proxy:7777",
            bootIdentity: "boot-after-restart",
        )
        let coordinator = fixture.coordinator(executor: executor)

        do {
            _ = try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(
                    host: "10.0.2.2",
                    port: 9101,
                    trafficID: "traffic-boot-fence-configure",
                ),
            )
            Issue.record("Expected the configure boot fence to fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
        }

        #expect(await executor.proxy == "10.0.2.2:9101")
    }

    @Test("Clear never restores the old boot snapshot after the boot fence changes")
    func clearSkipsRollbackOnChangedBoot() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33)
        let coordinator = fixture.coordinator(executor: executor)
        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(trafficID: "traffic-boot-fence-clear"),
        )
        await executor.setBootIdentity("boot-after-restart")

        do {
            try await coordinator.clear(instance: fixture.instance, owner: fixture.owner)
            Issue.record("Expected the clear boot fence to fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
        }

        #expect(await executor.proxy == ":0")
    }

    @Test("Configure rolls back and withholds ownership when Session instance confirmation fails")
    func configureRequiresSessionInstanceConfirmation() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33, initialProxy: "previous.proxy:7777")
        let coordinator = fixture.coordinator(executor: executor)

        do {
            _ = try await coordinator.configure(
                instance: fixture.instance,
                owner: fixture.owner,
                request: fixture.request(trafficID: "traffic-confirm-configure"),
                confirmInstance: rejectNetworkInstanceConfirmation,
            )
            Issue.record("Expected Session instance confirmation to fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
        }

        #expect(await executor.proxy == "previous.proxy:7777")
        do {
            _ = try await coordinator.probe(
                instance: fixture.instance,
                owner: fixture.owner,
                request: NetworkProxyProbeRequest(
                    trafficID: "traffic-confirm-configure",
                    applicationID: fixture.applicationID,
                ),
            )
            Issue.record("Expected failed configure to publish no ownership")
        } catch let error as TrailError {
            #expect(error.code == .sessionStale)
        }
    }

    @Test("Clear restores the proxy and retains ownership when instance confirmation fails")
    func clearRequiresSessionInstanceConfirmation() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33)
        let coordinator = fixture.coordinator(executor: executor)
        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(trafficID: "traffic-confirm-clear"),
        )

        do {
            try await coordinator.clear(
                instance: fixture.instance,
                owner: fixture.owner,
                confirmInstance: rejectNetworkInstanceConfirmation,
            )
            Issue.record("Expected Session instance confirmation to fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
        }

        #expect(await executor.proxy == "127.0.0.1:8888")
        let retained = try await coordinator.probe(
            instance: fixture.instance,
            owner: fixture.owner,
            request: NetworkProxyProbeRequest(
                trafficID: "traffic-confirm-clear",
                applicationID: fixture.applicationID,
            ),
        )
        #expect(retained.verified)

        try await coordinator.clear(instance: fixture.instance, owner: fixture.owner)
        do {
            try await coordinator.clear(
                instance: fixture.instance,
                owner: fixture.owner,
                confirmInstance: rejectNetworkInstanceConfirmation,
            )
            Issue.record("Expected idempotent clear to confirm the Session instance")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
        }
    }

    @Test("Probe publishes no payload when Session instance confirmation fails")
    func probeRequiresSessionInstanceConfirmation() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33)
        let coordinator = fixture.coordinator(executor: executor)
        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(trafficID: "traffic-confirm-probe"),
        )

        do {
            _ = try await coordinator.probe(
                instance: fixture.instance,
                owner: fixture.owner,
                request: NetworkProxyProbeRequest(
                    trafficID: "traffic-confirm-probe",
                    applicationID: fixture.applicationID,
                ),
                confirmInstance: rejectNetworkInstanceConfirmation,
            )
            Issue.record("Expected Session instance confirmation to fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
        }
    }

    @Test("Clear is owner-fenced and idempotent for the released owner")
    func clearIsFencedAndIdempotent() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33, zygotePIDs: ["551"])
        let coordinator = fixture.coordinator(executor: executor)
        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                caCertificatePath: "/tmp/trail-ca.pem",
                trafficID: "traffic-clear",
            ),
        )

        try await coordinator.clear(instance: fixture.instance, owner: fixture.owner)
        #expect(await executor.proxy == ":0")
        // The proven Android lifecycle is install-on-activate, boot-scoped CA. Clear must not
        // unmount a system store behind unrelated processes; the inert bind mount dies on reboot.
        #expect(await executor.caMountedGlobally)
        #expect(await executor.caNamespacePIDs.contains("551"))
        #expect(
            await executor.shellScripts.allSatisfy {
                !$0.contains(" -- umount ") && !$0.hasPrefix("umount ")
            },
        )
        let countAfterFirstClear = await executor.commands.count
        try await coordinator.clear(instance: fixture.instance, owner: fixture.owner)
        #expect(await executor.commands.count == countAfterFirstClear)

        // With no capture recorded any owner may clear: the proxy a vanished capture left in the guest
        // is removed instead of being refused as stale. The fence only holds while a capture is active.
        let stale = AndroidNetworkOwnerIdentity(sessionID: "stale", generation: 1)
        try await coordinator.clear(instance: fixture.instance, owner: stale)
        #expect(await executor.proxy == ":0")
    }

    @Test("A newer generation may replace the owner while stale and conflicting claims fail")
    func ownerGenerationFence() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33)
        let coordinator = fixture.coordinator(executor: executor)
        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(trafficID: "traffic-owner-one"),
        )

        let older = AndroidNetworkOwnerIdentity(sessionID: "older", generation: 0)
        do {
            _ = try await coordinator.configure(
                instance: fixture.instance,
                owner: older,
                request: fixture.request(trafficID: "traffic-owner-old"),
            )
            Issue.record("Expected stale generation rejection")
        } catch let error as TrailError {
            #expect(error.code == .sessionStale)
        }

        let conflict = AndroidNetworkOwnerIdentity(sessionID: "conflict", generation: 1)
        do {
            _ = try await coordinator.configure(
                instance: fixture.instance,
                owner: conflict,
                request: fixture.request(trafficID: "traffic-owner-conflict"),
            )
            Issue.record("Expected equal-generation claim conflict")
        } catch let error as TrailError {
            #expect(error.code == .claimConflict)
        }

        let newer = AndroidNetworkOwnerIdentity(sessionID: "newer", generation: 2)
        let result = try await coordinator.configure(
            instance: fixture.instance,
            owner: newer,
            request: fixture.request(port: 9090, trafficID: "traffic-owner-new"),
        )
        #expect(result.proxy == "127.0.0.1:9090")
    }

    @Test("Probe proves proxy, process, CA namespace, traffic identity, and boot fence")
    func probeProvesNativeState() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(
            apiLevel: 34,
            zygotePIDs: ["601"],
            applicationPIDs: ["701"],
        )
        let coordinator = fixture.coordinator(executor: executor)
        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                caCertificatePath: "/tmp/trail-ca.pem",
                trafficID: "traffic-probe",
            ),
        )

        let verified = try await coordinator.probe(
            instance: fixture.instance,
            owner: fixture.owner,
            request: NetworkProxyProbeRequest(
                trafficID: "traffic-probe",
                applicationID: fixture.applicationID,
            ),
        )
        #expect(verified.verified)
        #expect(verified.trafficID == "traffic-probe")
        #expect(verified.processID == 701)

        let mismatch = try await coordinator.probe(
            instance: fixture.instance,
            owner: fixture.owner,
            request: NetworkProxyProbeRequest(
                trafficID: "traffic-other",
                applicationID: fixture.applicationID,
            ),
        )
        #expect(mismatch.verified == false)
        #expect(mismatch.reason == "network-traffic-mismatch")

        let changedBoot = AndroidEmulatorRunningInstance(
            deviceID: fixture.instance.deviceID,
            serial: fixture.instance.serial,
            bootIdentity: "boot-network-changed",
        )
        let bootMismatch = try await coordinator.probe(
            instance: changedBoot,
            owner: fixture.owner,
            request: NetworkProxyProbeRequest(
                trafficID: "traffic-probe",
                applicationID: fixture.applicationID,
            ),
        )
        #expect(bootMismatch.verified == false)
        #expect(bootMismatch.reason == "device-boot-changed")

        await executor.setProxy("other.proxy:1234")
        let nativeMismatch = try await coordinator.probe(
            instance: fixture.instance,
            owner: fixture.owner,
            request: NetworkProxyProbeRequest(
                trafficID: "traffic-probe",
                applicationID: fixture.applicationID,
            ),
        )
        #expect(nativeMismatch.verified == false)
        #expect(nativeMismatch.reason == "android-global-proxy-mismatch")
    }

    @Test("Probe does not accept a globally visible CA when no zygote namespace exists")
    func probeRequiresZygoteNamespace() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33, zygotePIDs: ["611"])
        let coordinator = fixture.coordinator(executor: executor)
        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(
                caCertificatePath: "/tmp/trail-ca.pem",
                trafficID: "traffic-zygote-probe",
            ),
        )
        await executor.setZygotePIDs([])

        let result = try await coordinator.probe(
            instance: fixture.instance,
            owner: fixture.owner,
            request: NetworkProxyProbeRequest(
                trafficID: "traffic-zygote-probe",
                applicationID: fixture.applicationID,
            ),
        )

        #expect(result.verified == false)
        #expect(result.reason == "android-certificate-authority-unavailable")
    }

    @Test("Probe preserves typed native transport errors")
    func probePreservesTypedTransportError() async throws {
        let fixture = try NetworkTestFixture()
        let executor = NetworkFakeExecutor(apiLevel: 33)
        let coordinator = fixture.coordinator(executor: executor)
        _ = try await coordinator.configure(
            instance: fixture.instance,
            owner: fixture.owner,
            request: fixture.request(trafficID: "traffic-probe-transport"),
        )
        await executor.failNext(containing: "settings get global http_proxy")

        do {
            _ = try await coordinator.probe(
                instance: fixture.instance,
                owner: fixture.owner,
                request: NetworkProxyProbeRequest(
                    trafficID: "traffic-probe-transport",
                    applicationID: fixture.applicationID,
                ),
            )
            Issue.record("Expected the typed transport failure to propagate")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(error.retryable)
        }
    }

    @Test("Capability discovery is truthful when host tooling is absent")
    func unavailableCapabilityDiagnostic() throws {
        let provider = AndroidEmulatorToolsProvider(
            environment: AndroidHostEnvironment(variables: [:]),
        )
        let capability = try #require(provider.networkCapabilities.first)

        #expect(capability.id == .network)
        #expect(capability.status == .unavailable)
        #expect(capability.operations.map(\.id) == ["clear", "configure", "probe"])
        #expect(capability.operations.allSatisfy { $0.status == .unavailable })
        #expect(capability.diagnostic?.code == "android_host_tool_not_found")
    }

    @Test("Degraded capability discovery documents conditional and boot-scoped CA support")
    func degradedCapabilityDocumentsCALifecycle() throws {
        let adb = AndroidResolvedHostTool(
            tool: .adb,
            executablePath: "/sdk/platform-tools/adb",
            source: .explicitOverride,
            searchAttempts: [],
        )
        let emulator = AndroidResolvedHostTool(
            tool: .emulator,
            executablePath: "/sdk/emulator/emulator",
            source: .explicitOverride,
            searchAttempts: [],
        )
        let provider = AndroidEmulatorToolsProvider(
            tools: AndroidHostToolResolution(adb: adb, emulator: emulator),
            commandExecutor: NetworkFakeExecutor(apiLevel: 33),
        )
        let capability = try #require(provider.networkCapabilities.first)

        #expect(capability.status == .degraded)
        #expect(capability.operations.first(where: { $0.id == "clear" })?.status == .ready)
        #expect(capability.operations.first(where: { $0.id == "configure" })?.status == .degraded)
        #expect(
            capability.operations.first(where: { $0.id == "configure" })?.diagnostic?.code
                == "android_network_ca_support_conditional",
        )
        #expect(capability.operations.first(where: { $0.id == "probe" })?.status == .ready)
        #expect(capability.diagnostic?.code == "android_network_ca_boot_scoped")
        #expect(
            capability.diagnostic?.fields.contains {
                $0.key == "lifecycle" && $0.value == "emulator-boot"
            } == true,
        )
    }
}

private func rejectNetworkInstanceConfirmation() async throws {
    throw TrailError(
        code: .deviceChanged,
        message: "Scripted Session instance confirmation failure.",
        retryable: true,
    )
}

private enum NetworkTestFailure: Error {
    case transactionQueueTimeout(expectedDepth: Int)
}

private func waitForTransactionQueueDepth(
    _ expectedDepth: Int,
    coordinator: AndroidNetworkCoordinator,
    deviceID: DeviceID,
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(5))
    while await coordinator.transactionQueueDepth(for: deviceID) != expectedDepth {
        guard clock.now < deadline else {
            throw NetworkTestFailure.transactionQueueTimeout(expectedDepth: expectedDepth)
        }
        await Task.yield()
    }
}

private struct NetworkTestFixture: Sendable {
    let applicationID = "com.example.Network"
    let instance: AndroidEmulatorRunningInstance
    let owner = AndroidNetworkOwnerIdentity(sessionID: "session-network", generation: 1)

    init() throws {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_9_API_36",
        )
        instance = AndroidEmulatorRunningInstance(
            deviceID: deviceID,
            serial: "emulator-5554",
            bootIdentity: "boot-network-test",
        )
    }

    func coordinator(executor: NetworkFakeExecutor) -> AndroidNetworkCoordinator {
        AndroidNetworkCoordinator(
            adbPath: "/sdk/platform-tools/adb",
            commandExecutor: executor,
            timeoutNanoseconds: 123_456_789,
            certificateFileNameResolver: { _ in "abc12345.0" },
        )
    }

    func request(
        host: String = "127.0.0.1",
        port: Int = 8888,
        caCertificatePath: String? = nil,
        trafficID: String,
    ) throws -> NetworkProxyConfiguration {
        try NetworkProxyConfiguration(
            host: host,
            port: port,
            caCertificatePath: caCertificatePath,
            trafficID: trafficID,
            applicationID: applicationID,
        )
    }
}

private actor NetworkFakeExecutor: AndroidCommandExecuting {
    private(set) var commands: [AndroidCommand] = []
    private(set) var shellScripts: [String] = []
    private(set) var proxy: String?
    private(set) var caMountedGlobally: Bool
    private(set) var caNamespacePIDs: Set<String>

    private let apiLevel: Int
    private let imageFlavor: String
    private var zygotePIDs: [String]
    private let applicationPIDs: [String]
    private var bootIdentity: String
    private let openSSLHash: String?
    private let rootEffective: Bool
    private let suspendAfterProxyValue: String?
    private let suspensionEntered: NetworkTestLatch?
    private var failOnceContaining: String?

    init(
        apiLevel: Int,
        imageFlavor: String = "sdk_gphone64_arm64-userdebug",
        initialProxy: String? = nil,
        zygotePIDs: [String] = [],
        applicationPIDs: [String] = [],
        caMountedGlobally: Bool = false,
        caNamespacePIDs: Set<String> = [],
        bootIdentity: String = "boot-network-test",
        openSSLHash: String? = nil,
        rootEffective: Bool = true,
        failOnceContaining: String? = nil,
        suspendAfterProxyValue: String? = nil,
        suspensionEntered: NetworkTestLatch? = nil,
    ) {
        self.apiLevel = apiLevel
        self.imageFlavor = imageFlavor
        proxy = initialProxy
        self.zygotePIDs = zygotePIDs
        self.applicationPIDs = applicationPIDs
        self.caMountedGlobally = caMountedGlobally
        self.caNamespacePIDs = caNamespacePIDs
        self.bootIdentity = bootIdentity
        self.openSSLHash = openSSLHash
        self.rootEffective = rootEffective
        self.failOnceContaining = failOnceContaining
        self.suspendAfterProxyValue = suspendAfterProxyValue
        self.suspensionEntered = suspensionEntered
    }

    func setProxy(_ value: String?) {
        proxy = value
    }

    func setBootIdentity(_ value: String) {
        bootIdentity = value
    }

    func setZygotePIDs(_ values: [String]) {
        zygotePIDs = values
    }

    func failNext(containing fragment: String) {
        failOnceContaining = fragment
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        try Task.checkCancellation()
        commands.append(command)
        if command.executable == "openssl" {
            return success(openSSLHash.map { "\($0)\n" } ?? "")
        }
        let joined = command.arguments.joined(separator: " ")
        if let fragment = failOnceContaining, joined.contains(fragment) {
            failOnceContaining = nil
            return failure()
        }

        if let scriptIndex = command.arguments.firstIndex(of: "-c"),
           command.arguments.indices.contains(scriptIndex + 1)
        {
            let framedScript = command.arguments[scriptIndex + 1]
            guard framedScript.hasPrefix("'"), framedScript.hasSuffix("'") else {
                return failure()
            }
            let script = String(framedScript.dropFirst().dropLast())
                .replacingOccurrences(of: "'\\''", with: "'")
            shellScripts.append(script)
            return shellResult(script)
        }

        let tail = Array(command.arguments.dropFirst(2))
        switch tail {
        case ["shell", "getprop", "ro.build.version.sdk"]:
            return success("\(apiLevel)\n")
        case ["shell", "getprop", "ro.build.flavor"]:
            return success("\(imageFlavor)\n")
        case ["shell", "getprop", "ro.product.name"],
             ["shell", "getprop", "ro.product.system.name"]:
            return success()
        case ["shell", "settings", "get", "global", "http_proxy"]:
            return success("\(proxy ?? "null")\n")
        case _
            where tail.count == 6
            && Array(tail.prefix(5)) == ["shell", "settings", "put", "global", "http_proxy"]:
            let value = tail[5]
            proxy = value
            if value == suspendAfterProxyValue {
                await suspensionEntered?.enter()
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
            return success()
        case ["shell", "settings", "delete", "global", "http_proxy"]:
            proxy = nil
            return success()
        case ["root"], ["wait-for-device"]:
            return success()
        case ["shell", "id"]:
            return rootEffective
                ? success("uid=0(root) gid=0(root)\n")
                : success("uid=2000(shell) gid=2000(shell)\n")
        case ["shell", "cat", "/proc/sys/kernel/random/boot_id"]:
            return success("\(bootIdentity)\n")
        default:
            if tail.first == "push" { return success() }
            return success()
        }
    }

    private func shellResult(_ script: String) -> AndroidCommandResult {
        if script.contains("pidof zygote zygote64") {
            return success(zygotePIDs.joined(separator: " "))
        }
        if script.contains("pidof 'com.example.Network'") {
            return success(applicationPIDs.joined(separator: " "))
        }
        if script.hasPrefix("[ -e ") {
            return caMountedGlobally ? success() : failure()
        }
        if script.contains(" -- ls ") {
            guard let pid = namespacePID(script) else { return failure() }
            return caNamespacePIDs.contains(pid) ? success() : failure()
        }
        if script.contains("nsenter --mount="), script.contains("mount -o bind") {
            if let pid = namespacePID(script) { caNamespacePIDs.insert(pid) }
            return success()
        }
        if script.hasPrefix("mount -o bind") {
            caMountedGlobally = true
            return success()
        }
        if script.contains("nsenter --mount="), script.contains(" -- umount ") {
            if let pid = namespacePID(script) { caNamespacePIDs.remove(pid) }
            return success()
        }
        if script.hasPrefix("umount ") {
            caMountedGlobally = false
            return success()
        }
        if script.contains("rm -rf '/data/local/tmp/trail-cacerts'") {
            return success()
        }
        return success()
    }

    private func namespacePID(_ script: String) -> String? {
        guard let start = script.range(of: "/proc/")?.upperBound,
              let end = script[start...].range(of: "/ns/mnt")?.lowerBound
        else { return nil }
        return String(script[start ..< end])
    }

    private func success(_ output: String = "") -> AndroidCommandResult {
        AndroidCommandResult(
            termination: .exited(0),
            standardOutput: output,
            standardError: "",
        )
    }

    private func failure() -> AndroidCommandResult {
        AndroidCommandResult(
            termination: .exited(17),
            standardOutput: "",
            standardError: "scripted failure",
        )
    }
}

private actor NetworkTestLatch {
    private var entered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() {
        entered = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}
