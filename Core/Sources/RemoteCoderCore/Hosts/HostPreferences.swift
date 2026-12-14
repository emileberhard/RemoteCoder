import Foundation

enum HostPreferences {
    private static let workingDirectoryKey = "codexWorkingDirectory"
    private static let remoteHomePathKeyPrefix = "gateway.remoteHomePath"
    private static let searchGatewayIDKeyPrefix = "gateway.searchGatewayID"
    private static let internalBatteryKeyPrefix = "gateway.internalBattery"
    private static let lastSeenKeyPrefix = "gateway.lastSeen"
    private static let unreachableSinceKeyPrefix = "gateway.unreachableSince"

    /// Per-host so one gateway's selected repository can never become another's
    /// working directory. `hostID: nil` addresses the pre-multi-host key and
    /// exists only for migration and previews.
    ///
    /// There is deliberately no shared fallback: the bundled `codexWorkdir` is
    /// one machine's repository path, and handing it to a newly added host would
    /// point that gateway at a directory it may not have. A host without a
    /// scoped value resolves its own remote home instead
    /// (`ChatTargetModel.adoptRemoteHomeAsWorkingDirectoryIfUnset`).
    static func workingDirectory(hostID: UUID?, defaults: UserDefaults = AppStorageScope.current.defaults) -> String? {
        trimmedNonEmpty(defaults.string(forKey: workingDirectoryKey(hostID: hostID)))
    }

    static func setWorkingDirectory(_ path: String, hostID: UUID?, defaults: UserDefaults = AppStorageScope.current.defaults) {
        defaults.set(path, forKey: workingDirectoryKey(hostID: hostID))
    }

    static func remoteHomePath(
        hostID: UUID?,
        defaults: UserDefaults = AppStorageScope.current.defaults
    ) -> String? {
        let value = defaults.string(forKey: remoteHomePathKey(hostID: hostID))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    static func setRemoteHomePath(
        _ path: String,
        hostID: UUID?,
        defaults: UserDefaults = AppStorageScope.current.defaults
    ) {
        defaults.set(path, forKey: remoteHomePathKey(hostID: hostID))
    }

    static func searchGatewayID(hostID: UUID, defaults: UserDefaults) -> UUID? {
        defaults.string(forKey: "\(searchGatewayIDKeyPrefix).\(hostID.uuidString)").flatMap(UUID.init(uuidString:))
    }

    static func setSearchGatewayID(_ id: UUID?, hostID: UUID, defaults: UserDefaults) {
        defaults.set(id?.uuidString, forKey: "\(searchGatewayIDKeyPrefix).\(hostID.uuidString)")
    }

    static func internalBattery(hostID: UUID, defaults: UserDefaults) -> Bool? {
        defaults.object(forKey: "\(internalBatteryKeyPrefix).\(hostID.uuidString)") as? Bool
    }

    static func setInternalBattery(_ internalBattery: Bool, hostID: UUID, defaults: UserDefaults) {
        defaults.set(internalBattery, forKey: "\(internalBatteryKeyPrefix).\(hostID.uuidString)")
    }

    static func lastSeen(hostID: UUID, defaults: UserDefaults) -> Date? {
        defaults.object(forKey: "\(lastSeenKeyPrefix).\(hostID.uuidString)") as? Date
    }

    static func setLastSeen(_ date: Date, hostID: UUID, defaults: UserDefaults) {
        defaults.set(date, forKey: "\(lastSeenKeyPrefix).\(hostID.uuidString)")
    }

    static func unreachableSince(hostID: UUID, defaults: UserDefaults) -> Date? {
        defaults.object(forKey: "\(unreachableSinceKeyPrefix).\(hostID.uuidString)") as? Date
    }

    static func setUnreachableSince(_ date: Date?, hostID: UUID, defaults: UserDefaults) {
        let key = "\(unreachableSinceKeyPrefix).\(hostID.uuidString)"
        if let date { defaults.set(date, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    static func remoteHomePathKey(hostID: UUID?) -> String {
        "\(remoteHomePathKeyPrefix).\(hostID?.uuidString ?? "default")"
    }

    static func workingDirectoryKey(hostID: UUID?) -> String {
        guard let hostID else { return workingDirectoryKey }
        return "\(workingDirectoryKey).\(hostID.uuidString)"
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }
}
