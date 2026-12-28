import Foundation

#if canImport(UIKit)
import UIKit
#endif

#if canImport(AdSupport)
import AdSupport
#endif

#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif

#if canImport(Network)
import Network
#endif

#if canImport(AdServices)
import AdServices
#endif

@available(iOS 15.0, *)
public class LinkrunnerSDK: @unchecked Sendable {
    // Configuration options
    @Synchronized private var hashPII: Bool = false
    @Synchronized private var disableIdfa: Bool = false
    /// Drops every device-level identifier; see `initialize(privacyMode:)`. Restored
    /// from storage in init so it holds before `initialize` runs on a later launch.
    @Synchronized private var privacyMode: Bool
    @Synchronized private var debug: Bool = false
    
    // Define a Sendable device data structure
    struct DeviceData: Sendable {
        var device: String
        /// Hardware model identifier, e.g. "iPhone17,3". Distinct from `device`, which
        /// is the generic family string ("iPhone") that UIDevice reports. Google's
        /// User-Agent spec requires the identifier form, and it cannot be derived
        /// server-side from anything else in the payload.
        var deviceModelIdentifier: String?
        var deviceName: String
        var systemVersion: String
        var brand: String
        var manufacturer: String
        var bundleId: String?
        var appVersion: String?
        var buildNumber: String?
        var connectivity: String
        var deviceDisplay: DisplayData
        var idfa: String?
        var idfv: String?
        var locale: String?
        var language: String?
        var country: String?
        var timezone: String?
        var timezoneOffset: Int?
        var userAgent: String?
        var installInstanceId: String
        var adservicesAttributionToken: String?
        /// Opaque Google ODM value. Never logged.
        var odmInfo: String?
        /// Seconds since epoch, microsecond precision, matching Google's `fot` contract.
        var firstOpenTimestamp: Double?
        var attStatus: String?
        var consent: LinkrunnerConsent?
        var privacyMode: Bool = false
        var buildFacts: BuildFacts? = nil

        struct DisplayData: Sendable {
            var width: Double
            var height: Double
            var scale: Double
        }
        
        // Convert to dictionary for network requests
        func toDictionary() -> SendableDictionary {
            var dict: SendableDictionary = [
                "device": device,
                "device_name": deviceName,
                "system_version": systemVersion,
                "brand": brand,
                "manufacturer": manufacturer,
                "connectivity": connectivity,
                "device_display": [
                    "width": deviceDisplay.width,
                    "height": deviceDisplay.height,
                    "scale": deviceDisplay.scale
                ] as [String: Any],
                "install_instance_id": installInstanceId
            ]
            
            if let deviceModelIdentifier = deviceModelIdentifier { dict["device_model"] = deviceModelIdentifier }
            if let bundleId = bundleId { dict["bundle_id"] = bundleId }
            if let appVersion = appVersion { dict["version"] = appVersion }
            if let buildNumber = buildNumber { dict["build_number"] = buildNumber }
            if let idfa = idfa { dict["idfa"] = idfa }
            if let idfv = idfv { dict["idfv"] = idfv }
            if let locale = locale { dict["locale"] = locale }
            if let language = language { dict["language"] = language }
            if let country = country { dict["country"] = country }
            if let timezone = timezone { dict["timezone"] = timezone }
            if let timezoneOffset = timezoneOffset { dict["timezone_offset"] = timezoneOffset }
            if let userAgent = userAgent { dict["user_agent"] = userAgent }
            if let adservicesAttributionToken = adservicesAttributionToken { dict["adservices_attribution_token"] = adservicesAttributionToken }
            if let odmInfo = odmInfo { dict["odm_info"] = odmInfo }
            if let firstOpenTimestamp = firstOpenTimestamp { dict["first_open_timestamp"] = firstOpenTimestamp }
            if let attStatus = attStatus { dict["att_status"] = attStatus }
            if let consent = consent, !consent.isEmpty { dict["consent"] = consent.toDictionary() }
            if privacyMode { dict["privacy_mode"] = true }
            if let buildFacts = buildFacts {
                for (key, value) in buildFacts.toDictionary() { dict[key] = value }
            }

            return dict
        }
    }
    // Network monitoring properties
#if canImport(Network)
    @Synchronized private var networkMonitor: NWPathMonitor? = nil
    @Synchronized private var currentConnectionType: String? = nil
#endif
    public static let shared = LinkrunnerSDK()
    
    @Synchronized private var token: String? = nil
    @Synchronized private var secretKey: String? = nil
    @Synchronized private var keyId: String? = nil

    // Time tracking for SKAN
    @Synchronized private var appInstallTime: Date? = nil

    // Google Ads consent, supplied by the host app's CMP. Restored from storage in init
    // so a returning user keeps their state without the app re-supplying it. Defaults to
    // all-unknown, reported as "not known" rather than assumed permissive.
    //
    // Assigned eagerly rather than `lazy`: this is read from `deviceData()` on every
    // request, and Swift's lazy initialization is not atomic, so concurrent API calls
    // could enter the initializer at once.
    @Synchronized private var consent: LinkrunnerConsent

    /// When enabled, consent is read from an IAB TCF CMP's `IABTCF_*` keys for any
    /// signal the app has not set explicitly. Opt-in — see `enableTCFConsentCollection`.
    @Synchronized private var tcfConsentCollectionEnabled = false

    /// Resolved once during `initialize` and reused for every subsequent payload.
    /// Never logged — see ODMService.
    @Synchronized private var odmInfo: String? = nil

    /// AdServices attribution token, cached for the process. Previously re-fetched on
    /// every request, which meant a synchronous `AAAttribution.attributionToken()` call
    /// on each network call rather than once per install.
    @Synchronized var cachedAttributionToken: String? = nil

    /// Hardware model identifier, resolved once. `deviceData()` runs on every request
    /// and the hardware cannot change mid-process, so there is no reason to call
    /// `uname` more than once.
    private let deviceModelIdentifier: String? = LinkrunnerSDK.readDeviceModelIdentifier()

    /// Upper bound on the ODM fetch during `initialize`. Google publishes no latency
    /// figure; this is our own bound, and should be tuned from measured p95.
    private static let ODM_FETCH_TIMEOUT: TimeInterval = 5.0
    
    // Request signing configuration
    private let requestInterceptor = RequestSigningInterceptor()
    private let baseUrl: String = {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["LINKRUNNER_DEBUG_BASE_URL"], !override.isEmpty {
            return override
        }
        #endif
        return "https://api.linkrunner.io"
    }()

    /// Requests that do not return data to the caller go through a durable queue.
    private let currentProject: CurrentProject
    private let requestStore: EventQueueStore
    let initGate = InitGate()
    private let heldRequests = HeldRequests()
    private let repeatedCalls: RepeatedCallQueue
    private let openGate = AppOpenGate(readOnScreen: { await LinkrunnerSDK.isActive() })
    private var attributionAnswers: AttributionAnswers!
    private var requestSender: RequestQueueSender!
    @Synchronized private var backgroundTaskId: Int? = nil

    /// Direct reads wait this long for init so the backend knows the install.
    private static let DIRECT_CALL_INIT_WAIT_MS = 5_000
    private static let LONGEST_DIRECT_RETRY_WAIT_MS: Int64 = 16_000
    /// `initialize` waits up to this long for init, matching the old retry window.
    private static let INITIALIZE_WAIT_MS = 30_000

    /// Static device fields read from UIKit once per process.
    struct StaticDeviceInfo: Sendable {
        var model: String
        var name: String
        var systemVersion: String
        var screenWidth: Double
        var screenHeight: Double
        var screenScale: Double
        var idfv: String?
        var userAgent: String
    }
    @Synchronized private var staticDeviceInfoTask: Task<StaticDeviceInfo, Never>? = nil

    
#if canImport(Network)
    private func setupNetworkMonitoring() {
        let monitor = NWPathMonitor()
        let isNew = $networkMonitor.withLock { current -> Bool in
            guard current == nil else { return false }
            current = monitor
            return true
        }
        guard isNew else { return }
        let queue = DispatchQueue(label: "NetworkMonitoring")
        
        // Initialize the connection type before starting the monitor
        self.currentConnectionType = "unknown"
        
        monitor.pathUpdateHandler = { [weak self] path in
            // Only check interface type when status is satisfied to avoid warnings
            if path.status == .satisfied {
                // Use a local variable to determine the connection type
                let connectionType: String
                
                // Simply check the interface type without accessing endpoints
                if path.usesInterfaceType(.wifi) {
                    connectionType = "wifi"
                } else if path.usesInterfaceType(.cellular) {
                    connectionType = "cellular"
                } else if path.usesInterfaceType(.wiredEthernet) {
                    connectionType = "ethernet"
                } else {
                    connectionType = "other"
                }
                
                // Update the connection type on the main object
                let wasOffline = self?.currentConnectionType == "disconnected"
                self?.currentConnectionType = connectionType
                if wasOffline { self?.kickQueue(resetBackoff: true) }
            } else {
                self?.currentConnectionType = "disconnected"
            }
        }
        
        monitor.start(queue: queue)
    }
#endif
    
    private init() {
        let currentProject = CurrentProject()
        self.currentProject = currentProject
        let requestStore = EventQueueStore(fileURL: { EventQueueStore.defaultFileURL() }, project: { currentProject.id })
        self.requestStore = requestStore
        let repeatedCalls = RepeatedCallQueue(
            store: requestStore,
            installedAt: { Int64(LinkrunnerSDK.getAppInstallTime().timeIntervalSince1970 * 1000) }
        )
        self.repeatedCalls = repeatedCalls
        self.consent = LinkrunnerSDK.loadPersistedConsent()
        self.privacyMode = UserDefaults.standard.bool(forKey: LinkrunnerSDK.PRIVACY_MODE_KEY)
        self.requestSender = RequestQueueSender(
            store: requestStore,
            gate: initGate,
            transport: { [weak self] endpoint, body in
                guard let self = self else { throw LinkrunnerError.invalidResponse }
                return try await self.sendOnce(endpoint: endpoint, body: body)
            },
            tokenProvider: { [weak self] in self?.token },
            installIdProvider: { [weak self] in await self?.getLinkRunnerInstallInstanceId() ?? "" },
            enrich: { [weak self] body, endpoint in self?.withMetaAnonymousId(body, endpoint: endpoint) ?? body },
            onResponses: { [weak self] kind, responses in
                guard let source = kind.skanSource else { return }
                await self?.processSKANResponses(responses, source: source)
            },
            onSent: { kind, body in repeatedCalls.onAccepted(kind, body: body) },
            firstInitPending: { UserDefaults.standard.bool(forKey: LinkrunnerSDK.FIRST_INIT_PENDING_KEY) }
        )
        let openGate = self.openGate
        self.attributionAnswers = AttributionAnswers(
            isOnScreen: { await LinkrunnerSDK.isOpenOrOpening(openGate) },
            currentOpen: { openGate.currentOpen }
        )
#if canImport(Network)
        setupNetworkMonitoring()
#endif
        observeAppLifecycle()
    }
    
    // MARK: - Public Methods
    
    /// Configure request signing using raw key data
    /// - Parameters:
    ///   - secretKey: Secret key for HMAC signing
    ///   - keyId: Key identifier for HMAC signing
    public func configureRequestSigning(secretKey: String, keyId: String) {
        requestInterceptor.configure(secretKey: secretKey, keyId: keyId)
    }
    
    /// Reset request signing configuration
    public func resetRequestSigning() {
        requestInterceptor.reset()
    }
    
    /// Set the Google Ads consent state.
    ///
    /// Call it before `initialize` so the first payload carries the correct state, and
    /// call it again whenever your CMP state changes — the new values replace the old
    /// ones and apply to every subsequent payload.
    ///
    /// The values are persisted, so a returning user keeps their consent state without
    /// the app having to re-supply it on every launch. Anything left `.unknown` is
    /// reported as unknown rather than assumed granted, and is omitted from the payload.
    ///
    /// - Parameter consent: consent signals from your Consent Management Platform.
    ///   See ``LinkrunnerConsent`` for what each signal means.
    public func setConsent(_ consent: LinkrunnerConsent) {
        $consent.withLock { current in
            guard consent != current else { return }
            current = consent
            persistConsent(consent)
        }
    }

    /// Collect Google Ads consent automatically from an IAB TCF v2.2/2.3 Consent
    /// Management Platform.
    ///
    /// When enabled, the SDK reads the CMP's standard `IABTCF_*` keys and derives
    /// `isEEA`, `hasConsentForDataUsage` and `hasConsentForAdsPersonalization`
    /// using Google's published TCF mapping. Call it before `initialize` so the first
    /// payload carries consent.
    ///
    /// Anything set explicitly via `setConsent` takes precedence over the TCF value,
    /// per signal — so you can let the CMP supply most of it and override one field.
    /// Signals the CMP has not written stay `.unknown` and are omitted from the payload.
    ///
    /// This is opt-in rather than automatic because interpreting a TC string on your
    /// behalf is a legal judgement. Only enable it if you use a TCF-compliant CMP;
    /// custom consent screens and Firebase Consent Mode do not write these keys.
    ///
    /// - Parameter enabled: whether to read consent from the TCF CMP
    public func enableTCFConsentCollection(_ enabled: Bool = true) {
        self.tcfConsentCollectionEnabled = enabled
    }

    /// Merges explicitly-set consent over TCF-derived consent, per signal.
    ///
    /// Read fresh on every payload rather than snapshotted at init: on first launch the
    /// CMP may not have resolved yet, so an early read would pin `.unknown` for the
    /// life of the process.
    private func resolveConsent() -> LinkrunnerConsent {
        let consent = self.consent
        guard tcfConsentCollectionEnabled else { return consent }

        let tcf = TCFConsent.read()
        // Explicit values win; fall back to TCF only where the app said nothing.
        return LinkrunnerConsent(
            isEEA: consent.isEEA == .unknown ? tcf.isEEA : consent.isEEA,
            hasConsentForDataUsage: consent.hasConsentForDataUsage == .unknown ? tcf.hasConsentForDataUsage : consent.hasConsentForDataUsage,
            hasConsentForAdsPersonalization: consent.hasConsentForAdsPersonalization == .unknown
                ? tcf.hasConsentForAdsPersonalization
                : consent.hasConsentForAdsPersonalization
        )
    }

    /// Initialize the Linkrunner SDK with your project token
    /// - Parameters:
    ///   - token: Your Linkrunner project token
    ///   - privacyMode: Stop collecting device-level identifiers: IDFA (and the ATT
    ///     prompt), IDFV, the device name and Google ODM, and skip SKAdNetwork
    ///     conversion updates. Only the SDK-generated install instance ID identifies
    ///     the install. Use it for apps directed at children. The value is persisted:
    ///     `true` stays on until you initialize with `false`, and `nil` keeps the
    ///     stored value (off by default).
    ///
    /// Reports one app open, however often it is called while the app stays open. When a push or background task starts
    /// the app, the open is reported once the user opens it; events and payments are still sent right away.
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func initialize(token: String, secretKey: String? = nil, keyId: String? = nil, disableIdfa: Bool? = false, debug: Bool? = false, privacyMode: Bool? = nil) async {
        // Applied before the token, so no request can be built with the old value.
        if let privacyMode = privacyMode {
            setPrivacyMode(privacyMode)
        }
        self.disableIdfa = disableIdfa ?? false
        self.debug = debug ?? false
        applyCredentials(token: token, secretKey: secretKey, keyId: keyId)
        queueHeldRequests()

        // Set app install time on first initialization
        let firstInstallTime = $appInstallTime.withLock { current -> Date? in
            guard current == nil else { return nil }
            let installTime = Self.getAppInstallTime()
            current = installTime
            return installTime
        }
        if let appInstallTime = firstInstallTime, !self.privacyMode {
            // Hand Google the same persisted install time Linkrunner already uses, so
            // the value is stable across launches instead of drifting each run.
            // Must happen before any conversion info is fetched.
            ODMService.shared.setFirstLaunchTime(appInstallTime)

            // Initialize SKAN with default values (0/low) on first init
            await SKAdNetworkService.shared.registerInitialConversionValue()
        }

        // Resolve Google ODM before the init call, since that request is what the
        // backend forwards as `first_open`. Bounded, and never fatal: on empty,
        // error or timeout we omit `odm_info` and carry on. Initialization must
        // never permanently depend on Google being reachable.
        if !self.privacyMode {
            await resolveODMInfo()
        }

        // A push or background task that starts the app must not cut a retry wait short.
        kickQueue(resetBackoff: await openGate.isOnScreen())

        let installInstanceId = await getLinkRunnerInstallInstanceId()
        let outcome = await openGate.submit(
            AppOpenGate.Request(token: token, disableIdfa: self.disableIdfa, privacyMode: self.privacyMode),
            firstInit: isFirstInitPending(installInstanceId)
        ) { [weak self] startedInBackground in
            await self?.queueInit(token: token, source: "GENERAL", debug: debug, startedInBackground: startedInBackground) ?? false
        }
        if outcome == .waiting {
            // The server already knows this install, so nothing needs to wait for this init.
            initGate.release()
        } else {
            await initGate.waitUntilOpen(installId: installInstanceId, timeoutMs: LinkrunnerSDK.INITIALIZE_WAIT_MS)
        }
        // A background task can end the app right after this returns, so the calls made before it must be on disk.
        await heldRequests.waitUntilSaved()
    }
    
    /// Signing is configured before the token is set, since the token is what lets the queue send.
    func applyCredentials(token: String, secretKey: String?, keyId: String?) {
        if let secretKey = secretKey, let keyId = keyId, !secretKey.isEmpty, !keyId.isEmpty {
            self.secretKey = secretKey
            self.keyId = keyId
            configureRequestSigning(secretKey: secretKey, keyId: keyId)
        }
        currentProject.use(token: token)
        self.token = token
    }

    var isRequestSigningConfigured: Bool { requestInterceptor.isConfigured }

    /// Whether privacy mode is on, as set by the last `initialize` that passed it.
    public func isPrivacyModeEnabled() -> Bool {
        privacyMode
    }

    /// Sets and persists privacy mode. Internal so tests can drive it without a network call.
    func setPrivacyMode(_ enabled: Bool) {
        // A saved answer can carry the IDFA.
        if enabled && !privacyMode { attributionAnswers.clear() }
        privacyMode = enabled
        UserDefaults.standard.set(enabled, forKey: LinkrunnerSDK.PRIVACY_MODE_KEY)
    }

    /// Enables or disables hashing of personally identifiable information (PII)
    /// - Parameter enabled: Whether PII hashing should be enabled
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func enablePIIHashing(_ enabled: Bool = true) {
        self.hashPII = enabled
    }
    
    /// Returns whether PII hashing is currently enabled
    /// - Returns: Boolean indicating if PII hashing is enabled
    public func isPIIHashingEnabled() -> Bool {
        return self.hashPII
    }
    
    /// Hashes a string using SHA-256 algorithm
    /// - Parameter input: The string to hash
    /// - Returns: Hashed string in hexadecimal format
    public func hashWithSHA256(_ input: String) -> String {
        let inputData = Data(input.utf8)
        let hashedData = SHA256.hash(data: inputData)
        let hashString = hashedData.compactMap { String(format: "%02x", $0) }.joined()
        return hashString
    }
    
    /// Register a user signup with Linkrunner
    /// - Parameter userData: User data to register
    /// - Parameter additionalData: Any additional data to include
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func signup(userData: UserData, additionalData: SendableDictionary? = nil) async {
        guard let customerUserId = userData.customerUserId else {
            #if DEBUG
            print("Linkrunner: Signup failed - userData.id is required")
            #endif
            return
        }
        setUserId(customerUserId)

        var requestData: SendableDictionary = [
            "user_data": userData.toDictionary(hashPII: self.hashPII),
            "platform": "IOS",
            "install_instance_id": await getLinkRunnerInstallInstanceId(),
            "time_since_app_install": getTimeSinceAppInstall()
        ]
        
        if let additionalData = additionalData { requestData["data"] = additionalData }

        await submit(.signup, body: requestData)
    }
    
    /// Set user data in Linkrunner.
    ///
    /// Can be called right after `initialize`: `userData.id` is optional here, so you can pass
    /// only analytics ids (Mixpanel, Amplitude, PostHog, ...) before your app knows the user.
    /// Linkrunner then sets its attribution properties on those tools' profiles.
    /// - Parameter userData: User data to set
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func setUserData(_ userData: UserData) async {
        // Only a real id replaces the stored customer user id; an id-less call must not
        // clear it (the Keychain helper deletes the key on nil/empty).
        if let customerUserId = userData.customerUserId {
            setUserId(customerUserId)
        }

        let requestData: SendableDictionary = [
            "user_data": userData.toDictionary(hashPII: self.hashPII),
            "install_instance_id": await getLinkRunnerInstallInstanceId()
        ]
        
        await submit(.setUserData, body: requestData)
    }

    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func setCustomerUserId(_ userId: String) async {
        if userId.isEmpty {
            #if DEBUG
            print("Linkrunner: setCustomerUserId failed - userId is empty")
            #endif
            return
        }

        let unsentId = UserDefaults.standard.string(forKey: LinkrunnerSDK.UNSENT_CUSTOMER_USER_ID_KEY)
        if let existing = getUserId(), existing == userId, unsentId != userId {
            return
        }

        // Kept until the request is saved, so an id held in memory when the app is killed is sent on the next call.
        UserDefaults.standard.set(userId, forKey: LinkrunnerSDK.UNSENT_CUSTOMER_USER_ID_KEY)
        setUserId(userId)

        let requestData: SendableDictionary = [
            "user_id": userId,
            "platform": "IOS",
            "install_instance_id": await getLinkRunnerInstallInstanceId()
        ]

        await submit(.setCustomerUserId, body: requestData)
    }

    /// Set additional integration data
    /// - Parameter integrationData: The integration data to set
    /// - Returns: The response from the server, if any
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func setAdditionalData(_ integrationData: IntegrationData) async {
        let integrationDict = integrationData.toDictionary()
        if integrationDict.isEmpty {
            #if DEBUG
            print("Linkrunner: setAdditionalData failed - Integration data is required")
            #endif
            return
        }
        
        let installInstanceId = await getLinkRunnerInstallInstanceId()
        let requestData: SendableDictionary = [
            "install_instance_id": installInstanceId,
            "integration_info": integrationDict,
            "platform": "IOS"
        ]
        
        await submit(.integrations, body: requestData)
    }
    
    /// Request App Tracking Transparency permission
    /// - Parameter completionHandler: Optional callback with the authorization status
    ///
    /// In privacy mode this never shows the prompt and reports the current status.
    public func requestTrackingAuthorization(completionHandler: (@Sendable (ATTrackingManager.AuthorizationStatus) -> Void)? = nil) {
        if privacyMode {
            let status = ATTrackingManager.trackingAuthorizationStatus
            if let completionHandler = completionHandler {
                Task { @MainActor in
                    completionHandler(status)
                }
            }
            return
        }
        DispatchQueue.main.async {
#if canImport(AppTrackingTransparency)
            ATTrackingManager.requestTrackingAuthorization { status in
                #if DEBUG
                var statusString = ""
                switch status {
                case .notDetermined: statusString = "Not Determined"
                case .restricted: statusString = "Restricted"
                case .denied: statusString = "Denied"
                case .authorized: statusString = "Authorized"
                @unknown default: statusString = "Unknown"
                }
                
                print("Linkrunner: Tracking authorization status: \(statusString)")
                #endif
                
                // Use Task to safely call the handler across isolation boundaries
                if let completionHandler = completionHandler {
                    Task { @MainActor in
                        completionHandler(status)
                    }
                }
            }
#else
            // Fallback when AppTrackingTransparency is not available
            #if DEBUG
            print("Linkrunner: AppTrackingTransparency not available")
            #endif
            if let completionHandler = completionHandler {
                Task { @MainActor in
                    completionHandler(.notDetermined)
                }
            }
#endif
        }
    }
    
    /// Track an in-app event. Put amount, paymentId and currency in eventData to record it as a payment.
    /// - Parameters:
    ///   - eventName: Name of the event; for a payment it is the payment type in reports and mappings
    ///   - eventData: Optional event data; a payment also needs userId, and status defaults to PAYMENT_COMPLETED
    ///   - eventId: Optional unique identifier to deduplicate events server-side
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func trackEvent(
        eventName: String,
        eventData: SendableDictionary? = nil,
        eventId: String? = nil
    ) async {
        let happenedAt = Self.nowMs()
        if eventName.isEmpty {
            #if DEBUG
            print("Linkrunner: trackEvent failed - Event name is required")
            #endif
            return
        }
        
        let payment: InAppPayment?
        let sentEventData: SendableDictionary?
        switch InAppPayment.extract(eventData) {
        case .success(let split):
            payment = split.payment
            sentEventData = split.eventData
        case .failure(let failure):
            #if DEBUG
            print("Linkrunner: trackEvent failed - \(failure)")
            #endif
            return
        }

        var requestData: SendableDictionary = [
            "event_name": eventName,
            "event_data": sentEventData as Any,
            "install_instance_id": await getLinkRunnerInstallInstanceId(),
            "time_since_app_install": getTimeSinceAppInstall(),
            "platform": "IOS",
            "event_timestamp": WireTime.string(happenedAt)
        ]
        
        // The backend counts one event per id, so a resend after a lost response is not a second event.
        requestData["event_id"] = eventId.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()

        let userId = getUserId().flatMap { $0.isEmpty ? nil : $0 }
        if let userId = userId {
            requestData["user_id"] = userId
        }

        if let payment = payment {
            requestData.merge(payment.requestFields) { _, new in new }
            #if DEBUG
            if userId == nil && payment.userId.isEmpty {
                print("Linkrunner: payment event \(eventName) sent without a user id; pass userId or call signup or setUserData first")
            }
            #endif
        }

        let priority = payment == nil ? EventQueueStore.priorityLow : EventQueueStore.priorityHigh
        if await submit(.event, body: requestData, priority: priority) {
            #if DEBUG
            print("Linkrunner: Queued event", eventName)
            #endif
        }
    }
    
    /// Capture a payment
    /// - Parameters:
    ///   - amount: Payment amount
    ///   - userId: User identifier
    ///   - paymentId: Payment identifier (required)
    ///   - type: Optional payment type
    ///   - status: Optional payment status
    ///   - eventData: Optional event data
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    @available(*, deprecated, message: "Use trackEvent(eventName:eventData:) with amount, paymentId and currency in eventData")
    public func capturePayment(
        amount: Double,
        userId: String,
        paymentId: String,
        type: PaymentType = .default,
        status: PaymentStatus = .completed,
        eventData: SendableDictionary? = nil
    ) async {
        let happenedAt = Self.nowMs()
        guard !paymentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            #if DEBUG
            print("Linkrunner: capturePayment failed - paymentId is required")
            #endif
            return
        }

        let resolvedUserId = userId.isEmpty ? (getUserId() ?? "") : userId

        var requestData: SendableDictionary = [
            "user_id": resolvedUserId,
            "platform": "IOS",
            "amount": amount,
            "event_data": eventData as Any,
            "install_instance_id": await getLinkRunnerInstallInstanceId(),
            "time_since_app_install": getTimeSinceAppInstall(),
            "payment_id": paymentId,
            "event_timestamp": WireTime.string(happenedAt)
        ]

        requestData["type"] = type.rawValue
        requestData["status"] = status.rawValue
        
        await submit(.capturePayment, body: requestData)
    }
    
    /// Remove a captured payment
    /// - Parameters:
    ///   - userId: User identifier
    ///   - paymentId: Optional payment identifier
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    @available(*, deprecated, message: "Send the same paymentId with status PAYMENT_CANCELLED through trackEvent(eventName:eventData:)")
    public func removePayment(userId: String, paymentId: String? = nil) async {
        if paymentId == nil && userId.isEmpty {
            #if DEBUG
            print("Linkrunner: removePayment failed - Either paymentId or userId must be provided")
            #endif
            return
        }
        
        var requestData: SendableDictionary = [
            "user_id": userId,
            "platform": "IOS",
            "install_instance_id": await getLinkRunnerInstallInstanceId()
        ]
        
        if let paymentId = paymentId {
            requestData["payment_id"] = paymentId
        }
        
        await submit(.removePayment, body: requestData)
    }
    
    /// Update the push notification token for the current user
    /// - Parameter pushToken: The push notification token to be associated with the user
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func setPushToken(_ pushToken: String) async {
        if pushToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            #if DEBUG
            print("Linkrunner: setPushToken failed - Push token cannot be empty")
            #endif
            return
        }
        
        let requestData: SendableDictionary = [
            "push_token": pushToken,
            "platform": "IOS",
            "install_instance_id": await getLinkRunnerInstallInstanceId()
        ]
        
        await submit(.pushToken, body: requestData)
    }
    
    /// Fetches attribution data for the current installation. In the background, and once an answer was received
    /// 24 hours or more after install, this is the answer saved on the device; it is refreshed while the app is on screen.
    /// - Returns: The attribution data response
    /// to ensure backward compatibility we return empty LRAttributionDataResponse on error
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func getAttributionData() async -> LRAttributionDataResponse {
        guard let token = self.token else {
            #if DEBUG
            print("GetAttributionData: SDK not initialized")
            #endif
            return LRAttributionDataResponse(
                attributionSource: "Error getting attribution data",
                campaignData: nil,  
                deeplink: nil
            )
        }
        
        let installInstanceId = await getLinkRunnerInstallInstanceId()
        let key = AttributionAnswers.key([token, installInstanceId, "\(privacyMode)", "\(disableIdfa)", getATTStatus() ?? ""])
        do {
            let data = try await attributionAnswers.get(
                key: key,
                installedAt: Int64(Self.getAppInstallTime().timeIntervalSince1970 * 1000)
            ) { [weak self] in
                guard let self = self else { throw LinkrunnerError.invalidResponse }
                return try await self.fetchAttributionData(token: token, installInstanceId: installInstanceId)
            }
            return try LRAttributionDataResponse(dictionary: data)
        } catch {
            #if DEBUG
            print("GetAttributionData: Failed to fetch attribution data - Error: \(error)")
            #endif
            return LRAttributionDataResponse(
                attributionSource: "Error getting attribution data",
                campaignData: nil,
                deeplink: nil
            )
        }
    }
    
    private func fetchAttributionData(token: String, installInstanceId: String) async throws -> SendableDictionary {
        await waitForInitSent(timeoutMs: LinkrunnerSDK.DIRECT_CALL_INIT_WAIT_MS)

        let requestData: SendableDictionary = [
            "token": token,
            "platform": "IOS",
            "install_instance_id": installInstanceId,
            "device_data": (await deviceData()).toDictionary(),
            "debug": self.debug
        ]
        let response = try await makeRequestWithoutRetry(
            endpoint: "/api/client/attribution-data",
            body: requestData
        )

        #if DEBUG
        print("LinkrunnerKit: Fetching attribution data")
        #endif

        guard let data = response["data"] as? SendableDictionary else { throw LinkrunnerError.invalidResponse }
        // Read here too, so an answer the app cannot use is never saved.
        _ = try LRAttributionDataResponse(dictionary: data)
        return data
    }

    /// Handle a deeplink for re-engagement attribution.
    /// Call this method when the app is opened via a deeplink, regardless of app state.
    /// - Parameter url: The full deeplink URL that opened the app
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    public func handleDeeplink(url: String?) async -> LRDeeplinkResponse {
        guard let deeplinkUrl = url, !deeplinkUrl.isEmpty else {
            #if DEBUG
            print("Linkrunner: handleDeeplink called with nil or empty URL, ignoring")
            #endif
            return LRDeeplinkResponse(deeplink: nil, isLinkrunner: false)
        }
        
        guard let token = self.token else {
            #if DEBUG
            print("Linkrunner: handleDeeplink failed - SDK not initialized. Call initialize() first.")
            #endif
            return LRDeeplinkResponse(deeplink: url, isLinkrunner: false)
        }
        
        #if DEBUG
        print("Linkrunner: handleDeeplink called.")
        #endif
        
        await waitForInitSent(timeoutMs: LinkrunnerSDK.DIRECT_CALL_INIT_WAIT_MS)

        let deviceDataDict = (await deviceData()).toDictionary()
        let installInstanceId = await getLinkRunnerInstallInstanceId()
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        
        let requestData: SendableDictionary = [
            "token": token,
            "platform": "IOS",
            "install_instance_id": installInstanceId,
            "deeplink_url": deeplinkUrl,
            "device_data": deviceDataDict,
            "timestamp": timestamp
        ]
        
        do {
            let response = try await makeRequest(
                endpoint: "/api/client/handle-deeplink",
                body: requestData
            )
            // A deep link can change the attribution.
            attributionAnswers.clear()
            repeatedCalls.onDeeplink()
            
            #if DEBUG
            print("Linkrunner: handleDeeplink successful")
            #endif
            
            // Process SKAN conversion values from response if present
            await processSKANResponses([response], source: "deeplink")
            
            if let data = response["data"] as? SendableDictionary {
                return LRDeeplinkResponse(dictionary: data)
            } else {
                #if DEBUG
                print("Linkrunner: handleDeeplink - Invalid response data")
                #endif
                return LRDeeplinkResponse(deeplink: deeplinkUrl, isLinkrunner: false)
            }
            
        } catch {
            #if DEBUG
            print("Linkrunner: handleDeeplink failed with error: \(error)")
            #endif
            return LRDeeplinkResponse(deeplink: deeplinkUrl, isLinkrunner: false)
        }
    }
    
    // MARK: - Private Methods
    
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    private func queueInit(token: String, source: String, link: String? = nil, debug: Bool? = false, startedInBackground: Bool?) async -> Bool {
        var deviceDataDict = (await deviceData()).toDictionary()
        if let startedInBackground = startedInBackground { deviceDataDict["started_in_background"] = startedInBackground }
        let installInstanceId = await getLinkRunnerInstallInstanceId()
        
        var requestData: SendableDictionary = [
            "token": token,
            "package_version": getPackageVersion(),
            "app_version": getAppVersion(),
            "device_data": deviceDataDict,
            "platform": "IOS",
            "source": source,
            "install_instance_id": installInstanceId,
            "debug": debug as Any
        ]
        
        if let link = link {
            requestData["link"] = link
        }

        guard enqueue(.initialize, body: requestData) else { return false }
        // Kept while the init is only in memory, so the next launch can send it again.
        if requestStore.isPersistent { UserDefaults.standard.removeObject(forKey: LinkrunnerSDK.FIRST_INIT_PENDING_KEY) }
        return true
    }
    
    /// Resolve the Google ODM value for this install, if one is available.
    ///
    /// Only fetches when we don't already hold a value, so this is effectively
    /// once-per-install: `ODMService` caches successes against the install instance
    /// and failures are left uncached so a later launch can retry.
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    private func resolveODMInfo() async {
        guard odmInfo == nil else { return }

        let installInstanceId = await getLinkRunnerInstallInstanceId()
        let (info, diagnostics) = await ODMService.shared.resolveInfo(
            installInstanceId: installInstanceId,
            timeout: LinkrunnerSDK.ODM_FETCH_TIMEOUT
        )
        odmInfo = info

        #if DEBUG
        // Diagnostics only. The raw value must never be logged, in any build.
        print("Linkrunner: odm_available=\(diagnostics.available) "
              + "odm_fetch_result=\(diagnostics.result.rawValue) "
              + "odm_fetch_latency_ms=\(diagnostics.latencyMs)")

        // TEMP DEBUG ONLY — remove before committing. Logs the raw odm_info value,
        // which this SDK otherwise deliberately never logs (see comments above).
        print("Linkrunner [TEMP DEBUG]: raw odm_info=\(info ?? "nil")")
        #endif
    }

    /// Get attribution token from AdServices framework
    ///
    /// Cached for the process: `AAAttribution.attributionToken()` is a synchronous
    /// call and this runs from `deviceData()`, which every request builds. Fetching
    /// it per request meant repeating that work on every event and payment call.
    /// A nil result is not cached, so a token that isn't ready yet is retried.
    /// - Returns: Attribution token string if available, nil otherwise
    func getAttributionToken() async -> String? {
        $cachedAttributionToken.withLock { cached -> String? in
            if let cached = cached {
                return cached
            }
            #if canImport(AdServices)
            do {
                let token = try AAAttribution.attributionToken()
                cached = token
                return token
            } catch {
                #if DEBUG
                print("Linkrunner: Failed to get attribution token: \(error)")
                #endif
                return nil
            }
            #else
            return nil
            #endif
        }
    }

    /// Hardware model identifier, e.g. "iPhone17,3".
    ///
    /// `UIDevice.current.model` only returns the generic family ("iPhone"), which is not
    /// enough for Google's App Conversion API User-Agent — its spec calls for the
    /// identifier form (`iPhone9,1`). Read from `uname` since there is no UIKit API for it.
    ///
    /// On the simulator `uname` reports the host architecture (`arm64`/`x86_64`), so we
    /// prefer the simulator's own model identifier to keep test payloads meaningful.
    private static func readDeviceModelIdentifier() -> String? {
        if let simulatorModel = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"],
           !simulatorModel.isEmpty {
            return simulatorModel
        }

        var systemInfo = utsname()
        guard uname(&systemInfo) == 0 else { return nil }

        let identifier = withUnsafeBytes(of: &systemInfo.machine) { rawBuffer -> String? in
            let bytes = rawBuffer.prefix { $0 != 0 }
            return String(bytes: bytes, encoding: .utf8)
        }

        guard let identifier = identifier, !identifier.isEmpty else { return nil }
        return identifier
    }

    /// Current App Tracking Transparency authorization.
    ///
    /// Sent as Apple's raw enum value (0 notDetermined, 1 restricted, 2 denied,
    /// 3 authorized) because that is the established `att_status` wire contract —
    /// the backend compares against "3" when resolving tracking consent. Do not
    /// switch this to a descriptive string without changing the consumers.
    ///
    /// Reported separately from consent: ATT governs IDFA access and is not
    /// equivalent to Google's ad user data or ad personalization signals.
    private func getATTStatus() -> String? {
        #if canImport(AppTrackingTransparency)
        return String(ATTrackingManager.trackingAuthorizationStatus.rawValue)
        #else
        return nil
        #endif
    }
    
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    private func makeRequestWithoutRetry(endpoint: String, body: SendableDictionary) async throws -> SendableDictionary {
        guard let url = URL(string: baseUrl + endpoint) else {
            throw LinkrunnerError.invalidUrl
        }
        
        var request = Self.clientRequest(url: url, body: body)
        
        do {
            request.httpBody = try JSONSerialization.data(
                withJSONObject: withMetaAnonymousId(body, endpoint: endpoint)
            )
        } catch {
            throw LinkrunnerError.jsonEncodingFailed
        }
        
        // This will automatically handle signing if credentials are configured
        let (responseData, response) = try await requestInterceptor.signAndSendRequest(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LinkrunnerError.invalidResponse
        }
        
        if httpResponse.statusCode < 200 || httpResponse.statusCode >= 300 {
            throw LinkrunnerError.httpError(httpResponse.statusCode)
        }
        
        // Parse response without retry logic
        guard let jsonResponse = try JSONSerialization.jsonObject(with: responseData) as? SendableDictionary else {
            throw LinkrunnerError.jsonDecodingFailed
        }
        
        return jsonResponse
    }
    
    /// The calls the backend reads the Meta anonymous ID from. Every other endpoint is left
    /// byte-for-byte as it was.
    private static let metaAnonymousIdEndpoints: Set<String> = [
        "/api/client/init",
        "/api/client/trigger",
        "/api/client/capture-event",
        "/api/client/capture-payment",
        "/api/client/attribution-data"
    ]

    /// Adds a top-level `meta_anonymous_id` when the host app bundles the Meta SDK and has
    /// stored an ID. Resolved as the request is sent, so a Meta SDK that starts late is
    /// picked up by the next call rather than needing an ordering guarantee at launch.
    /// Skipped in privacy mode, which drops every device-level identifier.
    func withMetaAnonymousId(_ body: SendableDictionary, endpoint: String) -> SendableDictionary {
        guard !privacyMode,
              Self.metaAnonymousIdEndpoints.contains(endpoint),
              let metaAnonymousId = MetaAnonymousIdReader.read() else {
            return body
        }

        var enriched = body
        enriched["meta_anonymous_id"] = metaAnonymousId
        return enriched
    }

    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    private func makeRequest(endpoint: String, body: SendableDictionary) async throws -> SendableDictionary {
        return try await makeRequestWithRetry(
            endpoint: endpoint,
            body: withMetaAnonymousId(body, endpoint: endpoint),
            attempt: 0
        )
    }
    
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    private func makeRequestWithRetry(endpoint: String, body: SendableDictionary, attempt: Int) async throws -> SendableDictionary {
        guard let url = URL(string: baseUrl + endpoint) else {
            throw LinkrunnerError.invalidUrl
        }
        
        var request = Self.clientRequest(url: url, body: body)
        
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            throw LinkrunnerError.jsonEncodingFailed
        }
        
        do {
            // This will automatically handle signing if credentials are configured
            let (responseData, response) = try await requestInterceptor.signAndSendRequest(request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw LinkrunnerError.invalidResponse
            }
            
            let statusCode = httpResponse.statusCode
            let shouldRetryHttp = (statusCode == 429) || (500...599).contains(statusCode)
            
            // Check for HTTP 500 errors that should trigger retry
            if shouldRetryHttp {
                if attempt < 4 {
                    #if DEBUG
                    print("Linkrunner: HTTP \(statusCode) on attempt \(attempt), retrying...")
                    #endif
                    let askedMs = RetryAfter.ms(from: httpResponse) ?? 0
                    // The app is waiting for this answer, so a long wait ends the call instead.
                    guard askedMs <= LinkrunnerSDK.LONGEST_DIRECT_RETRY_WAIT_MS else { throw LinkrunnerError.httpError(statusCode) }
                    return try await retryAfterDelay(endpoint: endpoint, body: body, attempt: attempt + 1, askedMs: askedMs)
                } else {
                    #if DEBUG
                    print("Linkrunner: HTTP \(statusCode) on final attempt \(attempt), failing")
                    #endif
                    throw LinkrunnerError.httpError(httpResponse.statusCode)
                }
            }
            
            if statusCode < 200 || statusCode >= 300 {
                throw LinkrunnerError.httpError(statusCode)
            }
            
            guard let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
                throw LinkrunnerError.jsonDecodingFailed
            }
            
            // Convert to SendableDictionary to ensure sendable compliance
            let sendableJson = json as SendableDictionary
            return sendableJson
            
        } catch {
            // Check if this is a retryable network error
            if isRetryableError(error) && attempt < 4 {
                #if DEBUG
                print("Linkrunner: Network error on attempt \(attempt), retrying... Error: \(error)")
                #endif
                return try await retryAfterDelay(endpoint: endpoint, body: body, attempt: attempt + 1)
            } else {
                #if DEBUG
                if attempt >= 4 {
                    print("Linkrunner: Network error on final attempt \(attempt), failing. Error: \(error)")
                } else {
                    print("Linkrunner: Non-retryable error: \(error)")
                }
                #endif
                throw error
            }
        }
    }
    
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    private func retryAfterDelay(endpoint: String, body: SendableDictionary, attempt: Int, askedMs: Int64 = 0) async throws -> SendableDictionary {
        // Calculate exponential backoff delay: 2s, 4s, 8s for attempts 1, 2, 3
        // Initial trigger is 0th attempt, then 4 retry attempts
        // Formula: baseDelay * (2 ^ (attempt - 1)), and anywhere in its second half so phones do not retry together
        let baseDelay: TimeInterval = 2.0
        let longest = baseDelay * pow(2.0, Double(attempt - 1))
        let delay = askedMs > 0 ? Double(askedMs) / 1000 + Double.random(in: 0...baseDelay) : Double.random(in: longest / 2...longest)
        
        #if DEBUG
        print("Linkrunner: Waiting \(delay) seconds before retry attempt \(attempt)")
        #endif
        
        // Task.sleep suspends the task for the specified duration
        // Task.sleep does not block the thread, other tasks can run on the same thread
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        
        return try await makeRequestWithRetry(endpoint: endpoint, body: body, attempt: attempt)
    }
    
    private func isRetryableError(_ error: Error) -> Bool {
        // Check for network connection errors
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .timedOut,
                 .cannotConnectToHost,
                 .cannotFindHost,
                 .dnsLookupFailed,
                 .badServerResponse,
                 .resourceUnavailable:
                return true
            default:
                return false
            }
        }
        
        return false
    }
    
    private func getPackageVersion() -> String {
        return "5.5.0" // Swift package version
    }
    
    private func getAppVersion() -> String {
        return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }
}

// MARK: - Device Data

@available(iOS 15.0, *)
extension LinkrunnerSDK {
    /// `askForTracking` false leaves the ATT prompt to init, so a call is saved without waiting for the user's answer.
    func deviceData(askForTracking: Bool = true) async -> DeviceData {
#if canImport(UIKit)
        let info = await staticDeviceInfo()
        let privacyMode = self.privacyMode
        // The user-assigned device name can contain a child's name; the generic model replaces it.
        let deviceName = privacyMode ? info.model : info.name

        let bundle = Bundle.main
        let bundleId = bundle.bundleIdentifier
        let appVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String
        let buildNumber = bundle.infoDictionary?["CFBundleVersion"] as? String

        let connectivity = getNetworkType()

        var idfa: String? = nil
        // Advertising ID - only collect if disableIdfa is false and privacy mode is off.
        // Privacy mode also guarantees the ATT prompt is never requested here.
        if !self.disableIdfa && !privacyMode {
#if canImport(AppTrackingTransparency)
            if askForTracking && ATTrackingManager.trackingAuthorizationStatus == .notDetermined {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async {
                        ATTrackingManager.requestTrackingAuthorization { _ in
                            continuation.resume()
                        }
                    }
                }
            }
            if ATTrackingManager.trackingAuthorizationStatus == .authorized {
#if canImport(AdSupport)
                idfa = ASIdentifierManager.shared().advertisingIdentifier.uuidString
#endif
            }
#endif
        }

        var idfv: String? = nil
        if !privacyMode {
            idfv = info.idfv
            if idfv == nil {
                idfv = await refreshIdfv()
            }
        }

        let locale = Locale.current
        let timezone = TimeZone.current

        return DeviceData(
            device: info.model,
            deviceModelIdentifier: self.deviceModelIdentifier,
            deviceName: deviceName,
            systemVersion: info.systemVersion,
            brand: "Apple",
            manufacturer: "Apple",
            bundleId: bundleId,
            appVersion: appVersion,
            buildNumber: buildNumber,
            connectivity: connectivity,
            deviceDisplay: DeviceData.DisplayData(width: info.screenWidth, height: info.screenHeight, scale: info.screenScale),
            idfa: idfa,
            idfv: idfv,
            locale: locale.identifier,
            language: locale.languageCode,
            country: locale.regionCode,
            timezone: timezone.identifier,
            timezoneOffset: timezone.secondsFromGMT() / 60,
            userAgent: info.userAgent,
            installInstanceId: await getLinkRunnerInstallInstanceId(),
            adservicesAttributionToken: await getAttributionToken(),
            odmInfo: self.privacyMode ? nil : self.odmInfo,
            firstOpenTimestamp: (self.appInstallTime ?? Self.getAppInstallTime()).timeIntervalSince1970,
            attStatus: self.getATTStatus(),
            consent: self.resolveConsent(),
            privacyMode: self.privacyMode,
            buildFacts: BuildFacts.current
        )
#else
        return DeviceData(
            device: "Unknown",
            deviceModelIdentifier: self.deviceModelIdentifier,
            deviceName: "Unknown",
            systemVersion: "Unknown",
            brand: "Apple",
            manufacturer: "Apple",
            bundleId: nil,
            appVersion: nil,
            buildNumber: nil,
            connectivity: "unknown",
            deviceDisplay: DeviceData.DisplayData(width: 0, height: 0, scale: 1),
            idfa: nil,
            idfv: nil,
            locale: nil,
            language: nil,
            country: nil,
            timezone: nil,
            timezoneOffset: nil,
            userAgent: nil,
            installInstanceId: await getLinkRunnerInstallInstanceId(),
            adservicesAttributionToken: await getAttributionToken(),
            odmInfo: self.privacyMode ? nil : self.odmInfo,
            firstOpenTimestamp: (self.appInstallTime ?? Self.getAppInstallTime()).timeIntervalSince1970,
            attStatus: self.getATTStatus(),
            consent: self.resolveConsent(),
            privacyMode: self.privacyMode,
            buildFacts: BuildFacts.current
        )
#endif
    }

#if canImport(UIKit)
    /// Concurrent callers share one main-actor read for the life of the process.
    private func staticDeviceInfo() async -> StaticDeviceInfo {
        let task = $staticDeviceInfoTask.withLock { current -> Task<StaticDeviceInfo, Never> in
            if let existing = current { return existing }
            let created = Task { await LinkrunnerSDK.readStaticDeviceInfo() }
            current = created
            return created
        }
        return await task.value
    }

    @MainActor
    private static func readStaticDeviceInfo() -> StaticDeviceInfo {
        let device = UIDevice.current
        let screen = UIScreen.main
        let appInfo = Bundle.main.infoDictionary
        let appVersion = appInfo?["CFBundleShortVersionString"] as? String ?? "Unknown"
        let buildNumber = appInfo?["CFBundleVersion"] as? String ?? "Unknown"
        return StaticDeviceInfo(
            model: device.model,
            name: device.name,
            systemVersion: device.systemVersion,
            screenWidth: screen.bounds.width,
            screenHeight: screen.bounds.height,
            screenScale: screen.scale,
            idfv: device.identifierForVendor?.uuidString,
            userAgent: "Linkrunner-iOS/\(appVersion) (\(device.model); iOS \(device.systemVersion); Build/\(buildNumber))"
        )
    }

    /// IDFV can be nil until first unlock after a restart, so a nil value is re-read.
    private func refreshIdfv() async -> String? {
        guard let idfv = await MainActor.run(body: { UIDevice.current.identifierForVendor?.uuidString }) else {
            return nil
        }
        var info = await staticDeviceInfo()
        info.idfv = idfv
        let updated = info
        staticDeviceInfoTask = Task { updated }
        return idfv
    }
#endif

    private func getNetworkType() -> String {
#if canImport(Network)
        // Using a static property to keep track of the network type
        // This helps avoid creating a new monitor for each call
        if networkMonitor == nil {
            setupNetworkMonitoring()
            // Return "unknown" immediately after setup to avoid race condition
            return "unknown"
        }
        
        // Thread-safe access to the current connection type
        let connectionType = currentConnectionType ?? "unknown"
        return connectionType
#else
        // Fallback for platforms where Network framework is not available
        return "unknown"
#endif
    }
}

// MARK: - Storage Methods

extension LinkrunnerSDK {
    private static let STORAGE_KEY = "linkrunner_install_instance_id"
    private static let DEEPLINK_URL_STORAGE_KEY = "linkrunner_deeplink_url"
    /// Written with a new id and removed once its first init is saved; ids from older SDK versions never have it.
    static let FIRST_INIT_PENDING_KEY = "linkrunner_first_init_pending"
    private static let ID_LENGTH = 20
    private static let installIdLock = NSLock()
    
    private func getLinkRunnerInstallInstanceId() async -> String {
        LinkrunnerSDK.installInstanceId(in: .standard)
    }

    /// Locked, so two calls at the same time on a new install get the same id.
    static func installInstanceId(in defaults: UserDefaults) -> String {
        installIdLock.lock(); defer { installIdLock.unlock() }
        if let installInstanceId = defaults.string(forKey: STORAGE_KEY) {
            return installInstanceId
        }

        let installInstanceId = generateRandomString(length: ID_LENGTH)
        // Written before the id, so a kill in between never leaves an id without it.
        defaults.set(true, forKey: FIRST_INIT_PENDING_KEY)
        defaults.set(installInstanceId, forKey: STORAGE_KEY)
        return installInstanceId
    }

    private func isFirstInitPending(_ installInstanceId: String) -> Bool {
        UserDefaults.standard.bool(forKey: LinkrunnerSDK.FIRST_INIT_PENDING_KEY) && !initGate.isSent(installId: installInstanceId)
    }
    
    private static func generateRandomString(length: Int) -> String {
        let chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        return String((0..<length).map { _ in
            chars.randomElement()!
        })
    }
    
    private static let USER_ID_STORAGE_KEY = "linkrunner_user_id"
    static let UNSENT_CUSTOMER_USER_ID_KEY = "linkrunner_unsent_customer_user_id"

    private func setUserId(_ userId: String?) {
        KeychainHelper.set(userId, forKey: LinkrunnerSDK.USER_ID_STORAGE_KEY)
    }

    private func getUserId() -> String? {
        return KeychainHelper.get(forKey: LinkrunnerSDK.USER_ID_STORAGE_KEY)
    }

    private func setDeeplinkURL(_ deeplinkURL: String) async {
        UserDefaults.standard.set(deeplinkURL, forKey: LinkrunnerSDK.DEEPLINK_URL_STORAGE_KEY)
    }
    
    private func getDeeplinkURL() async throws -> String? {
        return UserDefaults.standard.string(forKey: LinkrunnerSDK.DEEPLINK_URL_STORAGE_KEY)
    }
    
    // MARK: - Consent Storage

    private static let CONSENT_IS_EEA_KEY = "linkrunner_consent_is_eea"
    static let PRIVACY_MODE_KEY = "linkrunner_privacy_mode"
    private static let CONSENT_AD_USER_DATA_KEY = "linkrunner_consent_ad_user_data"
    private static let CONSENT_AD_PERSONALIZATION_KEY = "linkrunner_consent_ad_personalization"

    /// Reads consent stored by a previous session. Missing keys read back as `.unknown`,
    /// so an app that has never called `setConsent` is reported as unknown, not granted.
    static func loadPersistedConsent() -> LinkrunnerConsent {
        let defaults = UserDefaults.standard
        func status(_ key: String) -> ConsentStatus {
            guard let raw = defaults.string(forKey: key) else { return .unknown }
            return ConsentStatus(rawValue: raw) ?? .unknown
        }
        return LinkrunnerConsent(
            isEEA: status(CONSENT_IS_EEA_KEY),
            hasConsentForDataUsage: status(CONSENT_AD_USER_DATA_KEY),
            hasConsentForAdsPersonalization: status(CONSENT_AD_PERSONALIZATION_KEY)
        )
    }

    /// Persists the full triple, replacing whatever was stored before.
    ///
    /// `.unknown` is written out rather than skipped: if an app moves a signal back to
    /// unknown, leaving the old value on disk would keep reporting a choice the user
    /// no longer has.
    fileprivate func persistConsent(_ consent: LinkrunnerConsent) {
        let defaults = UserDefaults.standard
        defaults.set(consent.isEEA.rawValue, forKey: LinkrunnerSDK.CONSENT_IS_EEA_KEY)
        defaults.set(consent.hasConsentForDataUsage.rawValue, forKey: LinkrunnerSDK.CONSENT_AD_USER_DATA_KEY)
        defaults.set(consent.hasConsentForAdsPersonalization.rawValue, forKey: LinkrunnerSDK.CONSENT_AD_PERSONALIZATION_KEY)
    }

    // MARK: - App Install Time Tracking
    
    private static let APP_INSTALL_TIME_KEY = "linkrunner_app_install_time"
    
    private static func getAppInstallTime() -> Date {
        // Check if we already have the install time stored
        if let storedTimestamp = UserDefaults.standard.object(forKey: LinkrunnerSDK.APP_INSTALL_TIME_KEY) as? Date {
            return storedTimestamp
        }
        
        // If not stored, use current time as install time and store it
        let installTime = Date()
        UserDefaults.standard.set(installTime, forKey: LinkrunnerSDK.APP_INSTALL_TIME_KEY)
        return installTime
    }
    
    private func getTimeSinceAppInstall() -> TimeInterval {
        // Not read into memory yet when a call comes before `initialize`.
        guard let installTime = appInstallTime ?? UserDefaults.standard.object(forKey: LinkrunnerSDK.APP_INSTALL_TIME_KEY) as? Date else {
            return 0
        }
        return Date().timeIntervalSince(installTime)
    }
    
    // MARK: - SKAN Response Processing
    
    private func processSKANResponses(_ responses: [SendableDictionary], source: String) async {
        // Privacy mode keeps the app out of ad-network attribution APIs.
        if privacyMode { return }
        // Process SKAN data in background to avoid blocking main thread
        Task.detached(priority: .utility) {
            // One after the other, so a later event's value is never replaced by an earlier one's.
            for response in responses {
                await Self.updateConversionValue(from: response, source: source)
            }
        }
    }

    private static func updateConversionValue(from response: SendableDictionary, source: String) async {
        #if DEBUG
        print("LinkrunnerKit: Processing SKAN response from \(source)")
        print("LinkrunnerKit: Response: \(response)")
        #endif

        let response = response["data"] as? SendableDictionary ?? [:]
        // Extract SKAN conversion values from response
        guard let fineValue = response["fine_conversion_value"] as? Int else {
            return // No SKAN data in response
        }

        let coarseValue = response["coarse_conversion_value"] as? String
        let lockWindow = response["lock_postback"] as? Bool ?? false

        #if DEBUG
        print("LinkrunnerKit: Received SKAN values from \(source): fine=\(fineValue), coarse=\(coarseValue ?? "nil"), lock=\(lockWindow)")
        #endif

        // Update conversion value through SKAN service
        let success = await SKAdNetworkService.shared.updateConversionValue(
            fineValue: fineValue,
            coarseValue: coarseValue,
            lockWindow: lockWindow,
            source: source
        )

        #if DEBUG
        if success {
            print("LinkrunnerKit: Successfully updated SKAN conversion value from \(source)")
        } else {
            print("LinkrunnerKit: Failed to update SKAN conversion value from \(source)")
        }
        #endif
    }
}

// MARK: - Request Queue

@available(iOS 15.0, *)
extension LinkrunnerSDK {
    func kickQueue(resetBackoff: Bool = false) {
        guard let sender = requestSender else { return }
        Task { await sender.kick(resetBackoff: resetBackoff) }
    }

    static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Saves a call to the queue, or holds it in memory when `initialize` has not been called yet.
    @discardableResult
    private func submit(_ kind: QueuedRequestKind, body: SendableDictionary, priority: Int = EventQueueStore.priorityHigh) async -> Bool {
        let request = HeldRequest(kind: kind, body: body, priority: priority)
        if heldRequests.hold(request) { return true }
        await heldRequests.waitUntilSaved()
        return await enqueue(request)
    }

    /// Called once the token is set. Device data is read here, so it follows the settings given to `initialize`.
    private func queueHeldRequests() {
        heldRequests.release { held in
            // The init asks for tracking, so a held signup never keeps the calls behind it waiting for the user's answer.
            Task { for request in held { await enqueue(request, askForTracking: false) } }
        }
    }

    @discardableResult
    private func enqueue(_ request: HeldRequest, askForTracking: Bool = true) async -> Bool {
        var body = request.body
        switch request.kind {
        case .event, .setUserData:
            body["device_data"] = (await deviceData(askForTracking: false)).toDictionary()
        case .signup, .capturePayment, .removePayment:
            var data = body["data"] as? SendableDictionary ?? [:]
            data["device_data"] = (await deviceData(askForTracking: askForTracking && request.kind == .signup)).toDictionary()
            body["data"] = data
        default:
            break
        }
        let saved = enqueue(request.kind, body: body, priority: request.priority)
        if saved, request.kind == .setCustomerUserId,
           UserDefaults.standard.string(forKey: LinkrunnerSDK.UNSENT_CUSTOMER_USER_ID_KEY) == body["user_id"] as? String {
            UserDefaults.standard.removeObject(forKey: LinkrunnerSDK.UNSENT_CUSTOMER_USER_ID_KEY)
        }
        return saved
    }

    /// Saves the request without its token and returns once it is on disk.
    @discardableResult
    func enqueue(_ kind: QueuedRequestKind, body: SendableDictionary, priority: Int = EventQueueStore.priorityHigh) -> Bool {
        guard let payload = LinkrunnerSDK.queuePayload(for: body) else {
            #if DEBUG
            print("Linkrunner: \(kind.rawValue) not queued - body is not valid JSON")
            #endif
            return false
        }
        guard payload.utf8.count <= EventQueueStore.maxPayloadBytes else {
            #if DEBUG
            print("Linkrunner: \(kind.rawValue) not queued - request is larger than 256 KB")
            #endif
            return false
        }
        let insert = { _ = self.requestStore.insert(kind: kind.rawValue, payload: payload, priority: priority, now: Self.nowMs()) }
        if let call = RepeatedCall(kind: kind) {
            repeatedCalls.queueIfNeeded(call, body: body, projectToken: token, insert: insert)
        } else {
            insert()
        }
        kickQueue()
        return true
    }

    /// JSON for a queued row; the token is added again at send time.
    static func queuePayload(for body: SendableDictionary) -> String? {
        var stored = body
        stored.removeValue(forKey: "token")
        guard JSONSerialization.isValidJSONObject(stored),
              let data = try? JSONSerialization.data(withJSONObject: stored) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// A POST that names its project and install in headers too, so it can be identified without reading the body.
    static func clientRequest(url: URL, body: SendableDictionary) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        for (header, key) in [("X-LR-Project-Token", "token"), ("X-LR-Install-Id", "install_instance_id")] {
            // A value HTTP cannot carry is left out of the headers, so the request itself is still sent.
            guard let value = body[key] as? String,
                  value.contains(where: { $0 != " " }),
                  value.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else { continue }
            request.setValue(value, forHTTPHeaderField: header)
        }
        return request
    }

    /// One attempt with no retry; the queue owns retries.
    @available(iOS 15.0, macOS 12.0, watchOS 8.0, tvOS 15.0, *)
    func sendOnce(endpoint: String, body: SendableDictionary) async throws -> QueueAnswer {
        guard let url = URL(string: baseUrl + endpoint) else {
            throw URLError(.badURL)
        }
        var request = Self.clientRequest(url: url, body: body)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await requestInterceptor.signAndSendRequest(request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? SendableDictionary
        return QueueAnswer(status: http.statusCode, json: json, retryAfterMs: RetryAfter.ms(from: http))
    }

    func waitForInitSent(timeoutMs: Int) async {
        let installId = await getLinkRunnerInstallInstanceId()
        await initGate.waitUntilOpen(installId: installId, timeoutMs: timeoutMs)
    }

    func observeAppLifecycle() {
        guard let sender = requestSender else { return }
        let onIdle: @Sendable () -> Void = { [weak self] in self?.endBackgroundTask() }
        Task { await sender.setIdleHandler(onIdle) }
#if canImport(UIKit)
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.openGate.onAppShown()
            self?.kickQueue(resetBackoff: true)
        }
        // The queue file cannot be opened before the first unlock after a restart.
        center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: nil) { [weak self] _ in
            self?.kickQueue(resetBackoff: true)
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.kickQueue()
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.openGate.onAppLeft()
            self?.beginBackgroundTask()
            self?.kickQueue(resetBackoff: true)
        }
#endif
    }

    /// Without a UIApplication there is nothing to wait for, so the app counts as on screen.
    @MainActor
    private static func isActive() -> Bool {
#if canImport(UIKit)
        guard let app = sharedApplication() else { return true }
        return app.applicationState == .active
#else
        return true
#endif
    }

    /// A user launch calls the SDK just before the app becomes active, so this waits up to a second for that.
    private static func isOpenOrOpening(_ gate: AppOpenGate) async -> Bool {
        for _ in 0..<10 {
            if await gate.isOnScreen() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return await gate.isOnScreen()
    }

#if canImport(UIKit)
    /// Looked up at runtime so the SDK stays usable from app extensions.
    private static func sharedApplication() -> UIApplication? {
        let selector = NSSelectorFromString("sharedApplication")
        guard UIApplication.responds(to: selector) else { return nil }
        return UIApplication.perform(selector)?.takeUnretainedValue() as? UIApplication
    }
#endif

    private func beginBackgroundTask() {
#if canImport(UIKit)
        guard let app = Self.sharedApplication() else { return }
        let started = $backgroundTaskId.withLock { current -> Bool in
            guard current == nil else { return false }
            current = -1
            return true
        }
        guard started else { return }
        let id = app.beginBackgroundTask(withName: "LinkrunnerQueueFlush") { [weak self] in
            self?.endBackgroundTask()
        }
        if id == .invalid {
            backgroundTaskId = nil
        } else {
            backgroundTaskId = id.rawValue
        }
#endif
    }

    private func endBackgroundTask() {
#if canImport(UIKit)
        let id = $backgroundTaskId.withLock { current -> Int? in
            guard let value = current, value >= 0 else { return nil }
            current = nil
            return value
        }
        guard let id = id, let app = Self.sharedApplication() else { return }
        app.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: id))
#endif
    }
}
