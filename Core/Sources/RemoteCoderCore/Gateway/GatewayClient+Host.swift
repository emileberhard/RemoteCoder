import Foundation

extension GatewayClient {
    struct HostInfoResponse: Decodable, Sendable {
        let homeDirectory: String
        var hostname: String? = nil
        var automationsAuthority: String? = nil
        var speechAvailable: Bool? = nil
        var fleetLiveActivity: Bool? = nil
        var claudeQueue: Bool? = nil
        var claudeItemFork: Bool? = nil
        var codexItemFork: Bool? = nil
        var antigravityItemFork: Bool? = nil
        var hostId: UUID? = nil
        var conversationSearchOwnerId: UUID? = nil
        var conversationSearch: Bool? = nil
        var conversationSearchByMeaning: Bool? = nil
        var visualState: Bool? = nil
        var internalBattery: Bool? = nil
    }

    func registerDevice(_ request: DeviceRegistrationRequest) async throws -> DeviceRegistrationResponse {
        try await callDecodable(
            method: "devices/register",
            params: encodeToJSONValue(request),
            timeout: timeouts.request
        )
    }

    func unregisterDevice(deviceID: String) async throws {
        _ = try await call(
            method: "devices/unregister",
            params: encodeToJSONValue(GatewayRequestParams.Device(deviceId: deviceID)),
            timeout: timeouts.request
        )
    }

    func readHostInfo() async throws -> HostInfoResponse {
        try await callDecodable(method: "host/info", params: encodeToJSONValue(GatewayRequestParams.Empty()), timeout: timeouts.request)
    }

    func readVisualState(_ id: VisualID) async throws -> VisualState {
        struct Request: Encodable { let threadId: String; let title: String }
        return try await callDecodable(method: "visual/state/read",
            params: encodeToJSONValue(Request(threadId: id.conversation.threadID, title: id.title)),
            timeout: timeouts.request)
    }

    func writeVisualState(_ id: VisualID, json: String) async throws -> VisualState {
        struct Request: Encodable { let threadId: String; let title: String; let json: String }
        return try await callDecodable(method: "visual/state/write",
            params: encodeToJSONValue(Request(threadId: id.conversation.threadID, title: id.title, json: json)),
            timeout: timeouts.request)
    }

    func execCommand(_ argv: [String], cwd: String, timeout: Duration) async throws -> CodexAppServerV2.CommandExecResponse {
        let parts = timeout.components
        let milliseconds = min(120_000, max(1, parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000))
        let params = CodexAppServerV2.CommandExecParams(command: argv, cwd: cwd, timeoutMs: milliseconds,
            outputBytesCap: 1024 * 1024)
        return try await execCommand(params, deadline: .milliseconds(milliseconds) + .seconds(5))
    }

    func openLiveCommand(_ command: LiveCommandRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        guard let routes else { throw ClientError.invalidURL }
        return try await routes.openCommand(command)
    }

    func readActiveTurns() async throws -> CodexGatewayDaemon.ActiveTurnsResponse {
        try await callDecodable(method: "daemon/activeTurns", params: encodeToJSONValue(GatewayRequestParams.Empty()), timeout: timeouts.request)
    }

    func readFleetLiveActivity(hosts: [UUID]) async throws -> ActiveTasksLiveActivitySnapshot {
        try await callDecodable(
            method: "daemon/liveActivity/fleet",
            params: encodeToJSONValue(GatewayRequestParams.FleetLiveActivity(hosts: hosts.map(\.uuidString))),
            timeout: timeouts.request
        )
    }

    func takeOverConversation(threadID: String) async throws {
        _ = try await call(
            method: "conversation/takeOver",
            params: encodeToJSONValue(GatewayRequestParams.ThreadReference(threadId: threadID)),
            timeout: timeouts.threadSetup
        )
    }

    func renameThread(threadID: String, name: String) async throws {
        struct Request: Encodable { let threadId: String; let name: String }
        _ = try await call(
            method: "thread/name/set",
            params: encodeToJSONValue(Request(threadId: threadID, name: name)),
            timeout: timeouts.threadSetup
        )
    }

    func regenerateTitle(threadID: String) async throws {
        _ = try await call(
            method: "conversation/title/regenerate",
            params: encodeToJSONValue(GatewayRequestParams.ThreadReference(threadId: threadID)),
            timeout: timeouts.threadSetup
        )
    }

    func execCommand(
        command: [String],
        cwd: String? = nil
    ) async throws -> CodexAppServerV2.CommandExecResponse {
        precondition(!command.isEmpty, "command/exec requires a non-empty command")
        let params = CodexAppServerV2.CommandExecParams(
            command: command,
            cwd: cwd
        )
        return try await execCommand(params, deadline: timeouts.commandExec)
    }

    private func execCommand(_ params: CodexAppServerV2.CommandExecParams,
                             deadline: Duration) async throws -> CodexAppServerV2.CommandExecResponse {
        try await callDecodable(method: "command/exec", params: encodeToJSONValue(params), timeout: deadline)
    }

    func readDirectory(path: String) async throws -> CodexAppServerV2.FsReadDirectoryResponse {
        let params = CodexAppServerV2.FsReadDirectoryParams(path: path)
        return try await callDecodable(
            method: "fs/readDirectory",
            params: encodeToJSONValue(params),
            timeout: timeouts.request
        )
    }

    func listModels(cursor: String?) async throws -> CodexAppServerV2.ModelListResponse {
        let params = CodexAppServerV2.ModelListParams(cursor: cursor)
        return try await callDecodable(
            method: "model/list",
            params: encodeToJSONValue(params),
            timeout: timeouts.request
        )
    }
}

extension GatewayClient: DeviceRegistrationTransport {}
