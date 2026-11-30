#if DEBUG || !SWIFT_PACKAGE
enum ClientCapabilities {
    private static let common = [
        "delivery-preparing-v1", "developer-input-v1", "prepared-delivery-v1", "reconnect-v1",
        "receipt-v1", "replacement-proof-v2", "replacement-proof-v3", "developer-context-v1",
        "developer-inspection-v1", "developer-frame-timing-v1", "developer-environment-v1",
        "state-preserving-refresh-v1", "stateful-components-v1", "added-state-slots-v1",
        "prepared-receipt-query-v1", "prepared-receipt-fence-v1",
    ]
    static let deviceAdvertisement = common + ["foreground-install-v1"]
    #if os(iOS) && !targetEnvironment(simulator)
    static let advertisement = deviceAdvertisement
    #else
    static let advertisement = common
    #endif

    static func isValidAdvertisement(_ value: Any?) -> Bool {
        guard let capabilities = value as? [String], capabilities.count <= 64 else { return false }
        return capabilities.allSatisfy { !$0.isEmpty && $0.utf8.count <= 128 }
    }
}
#endif
