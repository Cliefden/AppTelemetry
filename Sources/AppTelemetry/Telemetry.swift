import Foundation
import os
import TelemetryDeck

/// The single, stable analytics surface for every app in the family.
///
/// Design goals, distilled from the per-app implementations this replaces:
/// - **Guarded no-op** (from Stokked's `AnalyticsService`): every call is inert
///   until `start(appID:)` runs with a real app ID, so instrumentation can be
///   sprinkled freely without worrying about init ordering or a placeholder ID.
/// - **Thin wrapper** (from ThenCam's `Analytics`): the rest of the app calls
///   `Telemetry.signal(_:_:)` and never imports TelemetryDeck directly (the SDK
///   is deliberately *not* re-exported, so the guards below can't be bypassed).
/// - **User identity on auth changes** (from Contrarian's `updateDefaultUserID`
///   calls in `AppState`): `identify(_:)` / `reset()` map the analytics user to
///   the Supabase user UUID so web + iOS signals deduplicate to one person.
/// - **User opt-out** (PORTFOLIO_STANDARD §Analytics): `setOptedOut(_:)` is
///   persisted in `UserDefaults` and checked both before the SDK is initialized
///   and on every send.
///
/// Call `start(appID:)` once, early, from the app's `init()`. TelemetryDeck app
/// IDs are NOT secret — they ship in the binary and only route signals to the
/// right TelemetryDeck app. All entry points are thread-safe.
public enum Telemetry {
    /// `UserDefaults` key holding the user's analytics opt-out choice.
    public static let optOutDefaultsKey = "AppTelemetry.optedOut"

    struct State {
        /// The real app ID passed to `start`, remembered even while opted out so
        /// that opting back in can initialize the SDK without a relaunch.
        var appID: String?
        /// Whether `TelemetryDeck.initialize` has run (at most once per process).
        var sdkInitialized = false
        /// Explicit TelemetryDeck test-mode override resolved by `start`
        /// (`nil` = the SDK default, i.e. test mode in DEBUG builds only).
        var testMode: Bool?
        /// The TelemetryDeck namespace passed to `start`.
        var namespace = Telemetry.defaultNamespace
        /// The user bound by `identify`, read when the SDK starts so that its
        /// very first signals already belong to that user.
        var userID: String?
    }

    /// The family's TelemetryDeck namespace (dashboard → Set Up App). Not a
    /// secret: like the app ID it ships in the binary and only routes signals.
    public static let defaultNamespace = "com.cliefden"

    /// SDK calls are `async` since TelemetryDeck 3, while these entry points are
    /// not. They run here one at a time, in the order they were made: the SDK
    /// ignores a user set before it has started, and events sent from separate
    /// tasks could overtake each other.
    private static let sdkCalls = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    private static func onSDK(_ call: @escaping @Sendable () async -> Void) {
        sdkCalls.withLock { last in
            let previous = last
            last = Task {
                await previous?.value
                await call()
            }
        }
    }

    /// Test hook: replaces the SDK's cache, network and storage.
    struct SDKParts: Sendable {
        var cache: any EventCaching
        var transmitter: any EventTransmitting
        var storage: any ProcessorStorage
    }
    static let sdkParts = OSAllocatedUnfairLock<SDKParts?>(initialState: nil)

    /// Test hook: when set, receives every `signal(_:_:)` call (before the
    /// enabled guard), so tests can assert on names/parameters without the SDK.
    typealias SignalSink = @Sendable (String, [String: String]) -> Void
    static let signalSink = OSAllocatedUnfairLock<SignalSink?>(initialState: nil)

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func idLooksReal(_ appID: String) -> Bool {
        let trimmed = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.hasPrefix("REPLACE_") && !trimmed.hasPrefix("YOUR_")
    }

    // MARK: - Opt-out

    /// `true` if the user has opted out of analytics. Persisted across launches.
    public static var isOptedOut: Bool {
        UserDefaults.standard.bool(forKey: optOutDefaultsKey)
    }

    /// Persist the user's analytics choice. Bind a Settings toggle to this.
    ///
    /// Opting out stops all further signals immediately — the app's and the
    /// SDK's own automatic session/retention signals. Opting back in
    /// re-enables a running SDK, or initializes it if `start(appID:)` already
    /// ran with a real ID while the user was opted out.
    public static func setOptedOut(_ optedOut: Bool) {
        UserDefaults.standard.set(optedOut, forKey: optOutDefaultsKey)
        if state.withLock({ $0.sdkInitialized }) {
            // Covers the SDK's own session signals too, and drops what is queued.
            // Reads the choice when it runs, so the latest one wins.
            onSDK { await TelemetryDeck.setAnalyticsDisabled(isOptedOut) }
        } else if !optedOut {
            initializeSDKIfNeeded(sendLaunchSignal: false)
        }
    }

    /// `true` when signals are actually being sent: the SDK is initialized with
    /// a real app ID and the user has not opted out.
    public static var isEnabled: Bool {
        state.withLock { $0.sdkInitialized } && !isOptedOut
    }

    // MARK: - Lifecycle

    /// Initialize TelemetryDeck. No-op (with a log line) if `appID` is a
    /// placeholder, which keeps un-provisioned apps like Ariman from crashing or
    /// emitting to a bogus app. If the user has opted out, the SDK is not
    /// initialized at all (until they opt back in). Safe to call more than once:
    /// only the first real app ID is used.
    ///
    /// - Parameters:
    /// The first call also records the install-date anchor (`installDate`,
    /// see `Telemetry+Helpers.swift`). That is local state only, so it happens
    /// even for a placeholder ID or an opted-out user.
    ///
    /// - Parameters:
    ///   - appID: TelemetryDeck app ID (dashboard → Create App → App ID).
    ///   - namespace: the TelemetryDeck organization's namespace, required by the
    ///     SDK since version 3. Default: the family's own.
    ///   - sendLaunchSignal: fire `Signal.appLaunched {daysSinceInstall}` right
    ///     after init. Default `true`.
    ///   - testMode: force TelemetryDeck test mode on/off. `nil` (default) turns
    ///     it on for bundle IDs ending in `.dev` / `.staging` (side-by-side
    ///     dogfood channels) and otherwise keeps the SDK default (test mode in
    ///     DEBUG builds only).
    public static func start(
        appID: String,
        namespace: String = defaultNamespace,
        sendLaunchSignal: Bool = true,
        testMode: Bool? = nil
    ) {
        recordInstallDateIfNeeded()
        guard idLooksReal(appID) else {
            AppLog.telemetry.info("TelemetryDeck app ID not set — analytics disabled")
            return
        }
        let accepted = state.withLock { s -> Bool in
            guard s.appID == nil else { return false }
            s.appID = appID
            s.namespace = namespace
            s.testMode = resolveTestMode(testMode, bundleID: Bundle.main.bundleIdentifier)
            return true
        }
        guard accepted else {
            AppLog.telemetry.debug("Telemetry.start called more than once — ignored")
            return
        }
        guard !isOptedOut else {
            AppLog.telemetry.info("User opted out of analytics — TelemetryDeck not initialized")
            return
        }
        initializeSDKIfNeeded(sendLaunchSignal: sendLaunchSignal)
    }

    private static func initializeSDKIfNeeded(sendLaunchSignal: Bool) {
        let pending = state.withLock { s -> State? in
            guard !s.sdkInitialized, s.appID != nil else { return nil }
            s.sdkInitialized = true
            return s
        }
        guard let pending, let appID = pending.appID else { return }
        onSDK { await startSDK(appID: appID, namespace: pending.namespace, testMode: pending.testMode) }
        if sendLaunchSignal {
            signal(Signal.appLaunched, ["daysSinceInstall": TelemetryBuckets.daysSinceInstall()])
        }
    }

    private static func startSDK(appID: String, namespace: String, testMode: Bool?) async {
        // `identify` usually follows `start` in the app's init. Wait for that to
        // finish, as SDK 2 did, or the launch signals would be sent for the
        // device and a signed-in person would count as two users.
        let userID = await MainActor.run { state.withLock { $0.userID } }
        let processors = TelemetryDeck.defaultProcessors(testMode: testMode)
        if let userID {
            // Not `defaultUser:`, which would come back after `reset()`.
            for case let processor as any UserIdentifierManaging in processors {
                await processor.setUserIdentifier(userID)
            }
        }
        await TelemetryDeck.setAnalyticsDisabled(isOptedOut)
        let parts = sdkParts.withLock { $0 }
        do {
            try await TelemetryDeck.initialize(
                configuration: TelemetryDeck.Config(appID: appID, namespace: namespace),
                processors: processors,
                cache: parts?.cache,
                transmitter: parts?.transmitter,
                storage: parts?.storage
            )
        } catch {
            AppLog.telemetry.error("TelemetryDeck did not start: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// `true` for side-by-side dogfood channels whose bundle ID ends in
    /// `.dev` or `.staging` (Celiador's convention).
    static func isTestChannel(bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return id.hasSuffix(".dev") || id.hasSuffix(".staging")
    }

    /// Explicit override wins; otherwise force test mode on for test channels
    /// and leave the SDK default (`nil`) everywhere else.
    static func resolveTestMode(_ explicit: Bool?, bundleID: String?) -> Bool? {
        if let explicit { return explicit }
        return isTestChannel(bundleID: bundleID) ? true : nil
    }

    /// The test-mode override `start` resolved (`nil` = SDK default).
    public static var testModeOverride: Bool? { state.withLock { $0.testMode } }

    // MARK: - Sending

    /// Send a signal. TelemetryDeck parameter values are strings by convention.
    /// Pass a `Signal` constant (`Telemetry.signal(Signal.trialStarted)`) for the
    /// shared vocabulary, or a raw string for one-offs.
    public static func signal(_ name: String, _ parameters: [String: String] = [:]) {
        if let sink = signalSink.withLock({ $0 }) { sink(name, parameters) }
        guard isEnabled else { return }
        onSDK {
            guard !isOptedOut else { return }
            await TelemetryDeck.event(name, parameters: EventParameters(parameters))
        }
    }

    /// Bind subsequent signals to a user (pass the Supabase user UUID). Call on
    /// sign-in / session restore. TelemetryDeck hashes it client-side, but the
    /// consuming app's privacy label / `PrivacyInfo.xcprivacy` must still declare
    /// analytics data as linked to the user's identity.
    public static func identify(_ userID: String) {
        guard isEnabled else { return }
        state.withLock { $0.userID = userID }
        onSDK { await TelemetryDeck.setUserIdentifier(userID) }
    }

    /// Clear the bound user. Call on sign-out.
    public static func reset() {
        let initialized = state.withLock { s -> Bool in
            s.userID = nil
            return s.sdkInitialized
        }
        guard initialized else { return }
        onSDK { await TelemetryDeck.setUserIdentifier(nil) }
    }

    // MARK: - Testing

    /// Test hook: the app ID remembered by `start`, if any.
    static var configuredAppID: String? { state.withLock { $0.appID } }

    /// Test hook: wait until every call made so far has reached the SDK.
    static func finishSDKCalls() async {
        await sdkCalls.withLock { $0 }?.value
    }

    /// Test hook: forget `start` state. Does not un-initialize the SDK.
    static func resetStateForTesting() {
        state.withLock { $0 = State() }
    }
}
