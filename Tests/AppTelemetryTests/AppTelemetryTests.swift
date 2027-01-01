import CryptoKit
import Foundation
import Testing
import TelemetryDeck
@testable import AppTelemetry

// These tests touch process-global state (Telemetry's start state and the
// opt-out flag in UserDefaults.standard), so they run serially. Only `withSDK`
// may call `start` with a real ID while opted in: anywhere else that would
// initialize the real SDK and send network traffic.
@Suite(.serialized)
struct TelemetryTests {
    init() {
        Telemetry.resetStateForTesting()
        UserDefaults.standard.removeObject(forKey: Telemetry.optOutDefaultsKey)
    }

    @Test(arguments: ["", "   ", "REPLACE_WITH_APP_ID", "YOUR_APP_ID"])
    func placeholderIDsAreRejected(_ id: String) {
        #expect(!Telemetry.idLooksReal(id))
    }

    @Test func realLookingIDIsAccepted() {
        #expect(Telemetry.idLooksReal("7C3B4A88-0000-0000-0000-000000000000"))
    }

    @Test func placeholderStartStaysDisabled() {
        Telemetry.start(appID: "REPLACE_ME")
        #expect(Telemetry.configuredAppID == nil)
        #expect(!Telemetry.isEnabled)
        // Guarded no-ops must not crash before start.
        Telemetry.signal(Signal.appLaunched)
        Telemetry.identify("user")
        Telemetry.reset()
    }

    @Test func optOutIsPersisted() {
        #expect(!Telemetry.isOptedOut)
        Telemetry.setOptedOut(true)
        #expect(Telemetry.isOptedOut)
        #expect(UserDefaults.standard.bool(forKey: Telemetry.optOutDefaultsKey))
        UserDefaults.standard.removeObject(forKey: Telemetry.optOutDefaultsKey)
        #expect(!Telemetry.isOptedOut)
    }

    @Test func startWhileOptedOutDoesNotInitializeAndIsIdempotent() {
        Telemetry.setOptedOut(true)
        Telemetry.start(appID: "AAAAAAAA-0000-0000-0000-000000000001")
        #expect(Telemetry.configuredAppID == "AAAAAAAA-0000-0000-0000-000000000001")
        #expect(!Telemetry.isEnabled)

        // A second start is ignored; the first real ID wins.
        Telemetry.start(appID: "BBBBBBBB-0000-0000-0000-000000000002")
        #expect(Telemetry.configuredAppID == "AAAAAAAA-0000-0000-0000-000000000001")
        #expect(!Telemetry.isEnabled)
        UserDefaults.standard.removeObject(forKey: Telemetry.optOutDefaultsKey)
    }

    /// Runs the real SDK with everything kept in memory, so nothing is sent.
    @MainActor
    private func withSDK(_ body: @MainActor (InMemoryEventCache) async throws -> Void) async throws {
        let cache = InMemoryEventCache()
        Telemetry.sdkParts.withLock {
            $0 = .init(cache: cache, transmitter: SpyEventTransmitter(), storage: InMemoryProcessorStorage())
        }
        defer { Telemetry.sdkParts.withLock { $0 = nil } }
        do { try await body(cache) } catch {
            await TelemetryDeck.terminate()
            throw error
        }
        await Telemetry.finishSDKCalls()
        await TelemetryDeck.terminate()
        await TelemetryDeck.setAnalyticsDisabled(false)
    }

    private func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    @Test func signalsFromLaunchBelongToTheUserIdentifiedRightAfterStart() async throws {
        try await withSDK { cache in
            Telemetry.start(appID: "AAAAAAAA-0000-0000-0000-000000000003")
            Telemetry.identify("user-1")
            Telemetry.signal("first", ["a": "1"])
            await Telemetry.finishSDKCalls()

            let events = await cache.pop()
            #expect(events.map(\.type).contains(Signal.appLaunched))
            #expect(events.map(\.type).contains("first"))
            #expect(events.allSatisfy { $0.clientUser == sha256("user-1") })
            #expect(events.first { $0.type == "first" }?.payload["a"] == .string("1"))
        }
    }

    @MainActor
    @Test func resetGoesBackToTheDeviceAndKeepsTheOrder() async throws {
        try await withSDK { cache in
            Telemetry.start(appID: "AAAAAAAA-0000-0000-0000-000000000004", sendLaunchSignal: false)
            for i in 0..<20 { Telemetry.signal("anonymous.\(i)") }
            Telemetry.identify("user-1")
            Telemetry.signal("signedIn")
            Telemetry.reset()
            Telemetry.signal("signedOut")
            await Telemetry.finishSDKCalls()

            let events = await cache.pop().filter { !$0.type.hasPrefix("TelemetryDeck.") }
            #expect(events.map(\.type) == (0..<20).map { "anonymous.\($0)" } + ["signedIn", "signedOut"])
            let signedIn = events.first { $0.type == "signedIn" }
            let signedOut = events.first { $0.type == "signedOut" }
            #expect(signedIn?.clientUser == sha256("user-1"))
            #expect(signedOut?.clientUser != sha256("user-1"))
        }
    }

    @MainActor
    @Test func optingOutDropsWhatIsQueuedAndOptingInResumes() async throws {
        try await withSDK { cache in
            Telemetry.start(appID: "AAAAAAAA-0000-0000-0000-000000000005")
            Telemetry.signal("before")
            Telemetry.setOptedOut(true)
            Telemetry.signal("while.out")
            await Telemetry.finishSDKCalls()
            #expect(await TelemetryDeck.isAnalyticsDisabled)
            #expect(await cache.count() == 0)

            Telemetry.setOptedOut(false)
            Telemetry.signal("after")
            await Telemetry.finishSDKCalls()
            let types = await cache.pop().map(\.type)
            #expect(types.contains("after"))
            #expect(!types.contains("before") && !types.contains("while.out"))
        }
    }

    @MainActor
    @Test func testModeReachesTheSDK() async throws {
        try await withSDK { cache in
            Telemetry.start(appID: "AAAAAAAA-0000-0000-0000-000000000006", testMode: false)
            await Telemetry.finishSDKCalls()
            let events = await cache.pop()
            #expect(!events.isEmpty)
            #expect(events.allSatisfy { $0.isTestMode == "false" })
        }
    }

    @Test func concurrentStartIsSafe() async {
        Telemetry.setOptedOut(true)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask { Telemetry.start(appID: "ID-\(i)", sendLaunchSignal: false) }
            }
        }
        #expect(Telemetry.configuredAppID?.hasPrefix("ID-") == true)
        #expect(!Telemetry.isEnabled)
        UserDefaults.standard.removeObject(forKey: Telemetry.optOutDefaultsKey)
    }
}

@Suite(.serialized)
struct AppLogTests {
    @Test func errorPayloadHasOnlyCategoryDomainAndCode() {
        let error = NSError(
            domain: "NSURLErrorDomain", code: -1009,
            userInfo: [NSURLErrorFailingURLStringErrorKey: "https://x.test/?token=secret"]
        )
        let params = AppLog.errorParameters("sync", error)
        #expect(params == ["category": "sync", "domain": "NSURLErrorDomain", "code": "-1009"])
    }

    @Test func subsystemOverrideApplies() {
        let original = AppLog.subsystem
        defer { AppLog.subsystem = original }
        _ = AppLog.telemetry // touching a logger first must not freeze the subsystem
        AppLog.subsystem = "com.example.widget"
        #expect(AppLog.subsystem == "com.example.widget")
        // reportError before start is a safe no-op for telemetry.
        AppLog.reportError("test", NSError(domain: "d", code: 1))
    }
}
