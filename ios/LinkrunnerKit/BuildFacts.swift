import Foundation

/// Facts about how the app was built and installed, sent in `device_data` so the server can tell test installs from live ones.
struct BuildFacts: Sendable, Equatable {
    static let VERSION = 2

    static let KEY_VERSION = "build_facts_version"
    static let KEY_IS_DEBUGGABLE = "is_debuggable"
    static let KEY_INSTALLER_PACKAGE = "installer_package"
    static let KEY_INITIATING_PACKAGE = "initiating_package"
    static let KEY_PACKAGE_SOURCE = "package_source"
    static let KEY_IS_EMULATOR = "is_emulator"
    static let KEY_APP_STORE_ENVIRONMENT = "app_store_environment"

    static let ENVIRONMENT_PRODUCTION = "production"
    static let ENVIRONMENT_SANDBOX = "sandbox"
    static let SANDBOX_RECEIPT_NAME = "sandboxReceipt"
    static let STORE_RECEIPT_NAME = "receipt"

    /// Profiles are tens of kilobytes; anything far larger is not parsed.
    static let MAX_PROFILE_BYTES = 2 * 1024 * 1024

    let isDebuggable: Bool
    let isEmulator: Bool
    let appStoreEnvironment: String

    /// Read once per process on first use; reads only local files and never waits on StoreKit.
    static let current: BuildFacts = BuildFacts.read(bundle: .main)

    func toDictionary() -> [String: Any] {
        return [
            BuildFacts.KEY_VERSION: BuildFacts.VERSION,
            BuildFacts.KEY_IS_DEBUGGABLE: isDebuggable,
            BuildFacts.KEY_INSTALLER_PACKAGE: "",
            BuildFacts.KEY_INITIATING_PACKAGE: "",
            BuildFacts.KEY_PACKAGE_SOURCE: -1,
            BuildFacts.KEY_IS_EMULATOR: isEmulator,
            BuildFacts.KEY_APP_STORE_ENVIRONMENT: appStoreEnvironment
        ]
    }

    static func read(bundle: Bundle) -> BuildFacts {
        var profileData: Data? = nil
        if let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision") {
            profileData = (try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data()
        }

        #if targetEnvironment(simulator)
        let isSimulator = true
        #else
        let isSimulator = false
        #endif

        return make(
            profileData: profileData,
            receiptFileName: bundle.appStoreReceiptURL?.lastPathComponent,
            isSimulator: isSimulator
        )
    }

    /// `profileData` is nil when the app has no embedded.mobileprovision.
    static func make(profileData: Data?, receiptFileName: String?, isSimulator: Bool) -> BuildFacts {
        let debuggable = profileData.flatMap { BuildFacts.getTaskAllow(fromProvisioningProfile: $0) } ?? false
        return BuildFacts(
            isDebuggable: debuggable,
            isEmulator: isSimulator,
            appStoreEnvironment: appStoreEnvironment(
                hasProvisioningProfile: profileData != nil,
                receiptFileName: receiptFileName,
                isSimulator: isSimulator
            )
        )
    }

    /// App Store builds carry no profile and a `receipt`; TestFlight and Xcode builds use `sandboxReceipt`; anything else is unknown.
    static func appStoreEnvironment(hasProvisioningProfile: Bool, receiptFileName: String?, isSimulator: Bool) -> String {
        if isSimulator { return "" }
        if receiptFileName == SANDBOX_RECEIPT_NAME { return ENVIRONMENT_SANDBOX }
        if hasProvisioningProfile { return ENVIRONMENT_SANDBOX }
        if receiptFileName == STORE_RECEIPT_NAME { return ENVIRONMENT_PRODUCTION }
        return ""
    }

    /// The profile is a CMS blob wrapping a plain XML plist, so the plist is cut out by its markers.
    static func provisioningProfilePlist(from data: Data) -> [String: Any]? {
        guard !data.isEmpty, data.count <= MAX_PROFILE_BYTES else { return nil }
        let xmlMarker = Data("<?xml".utf8)
        let plistMarker = Data("<plist".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let start = data.range(of: xmlMarker)?.lowerBound ?? data.range(of: plistMarker)?.lowerBound,
              let end = data.range(of: endMarker, options: [], in: start..<data.endIndex)?.upperBound
        else {
            return nil
        }
        let object = try? PropertyListSerialization.propertyList(from: data.subdata(in: start..<end), options: [], format: nil)
        return object as? [String: Any]
    }

    static func getTaskAllow(fromProvisioningProfile data: Data) -> Bool? {
        guard let plist = provisioningProfilePlist(from: data),
              let entitlements = plist["Entitlements"] as? [String: Any]
        else {
            return nil
        }
        return (entitlements["get-task-allow"] as? NSNumber)?.boolValue
    }
}
