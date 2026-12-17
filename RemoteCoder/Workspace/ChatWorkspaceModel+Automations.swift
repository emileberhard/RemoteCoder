import Foundation

extension ChatWorkspaceModel {
    /// The gateway reports the physical authority independently of the presented chat.
    var automationAuthority: AutomationManagement? {
        let authorities = Set(settings.hosts.compactMap {
            model(for: $0.id)?.directories.information?.automationsAuthority
        })
        guard authorities.count == 1, let name = authorities.first,
              let host = automationExecutionHost(name) else { return nil }
        return model(for: host.id)?.hostServices.automations
    }

    var automationAuthorityIsConnected: Bool {
        guard let authority = automationAuthority else { return false }
        return model(for: authority.hostID)?.isGatewayConnected == true
    }

    func refreshAutomationModels(host: String) async {
        guard let host = automationExecutionHost(host), let target = model(for: host.id) else { return }
        await target.refreshCodexModels()
    }

    func automationExecutionHost(_ name: String) -> GatewayHostConfiguration? {
        AutomationHostResolver.resolve(name, hosts: settings.hosts.map(\.configuration), reportedHostnames:
            Dictionary(uniqueKeysWithValues: settings.hosts.compactMap { host in
                model(for: host.id)?.directories.information?.hostname.map { (host.id, $0) }
            }))
    }

    func automationModels(host: String, provider: String) -> [ModelOption] {
        guard let host = automationExecutionHost(host), let provider = AgentProvider(rawValue: provider) else { return [] }
        guard let target = model(for: host.id) else { return [] }
        switch provider {
        case .codex: return target.codexModels.catalog?.entries.map(\.option).filter { $0.provider == .codex } ?? []
        case .claude: return ClaudeModelCatalog.families(in: target.codexModels.catalog)
        case .antigravity:
            let visibility = target.modelPickerPreferences.modelVisibility(for: .antigravity)
            return target.codexModels.catalog?.entries.map(\.option).filter {
                $0.provider == .antigravity && target.modelCatalog.isVisible($0, using: visibility)
            } ?? []
        }
    }

    func prepareAutomationConversation(_ route: AutomationExecutionRoute) async throws -> ConversationAddress {
        guard let host = automationExecutionHost(route.host) else { throw AutomationNavigationError.unavailable }
        let address = ConversationAddress(hostID: host.id, threadID: route.threadID)
        guard let target = model(for: address.hostID), !target.isRetired else { throw AutomationNavigationError.unavailable }
        await prepareAndRegister(target)
        try Task.checkCancellation()
        guard model(for: address.hostID) === target, target.isGatewayConnected else { throw AutomationNavigationError.unavailable }
        return address
    }

    func resolveAutomationChat(host name: String, threadID: String) async throws -> ConversationSwitchHeader {
        guard let host = automationExecutionHost(name), let target = model(for: host.id),
              let header = try await target.resolveSwitchHeader(threadID: threadID)
        else { throw AutomationNavigationError.unavailable }
        return header
    }

    func cachedAutomationChat(host name: String, threadID: String) -> ConversationSwitchHeader? {
        automationExecutionHost(name).flatMap { model(for: $0.id)?.switchDirectory.header(for: threadID) }
    }

    func linkedAutomations(hostID: UUID, threadID: String) -> LinkedAutomations? {
        guard let authority = automationAuthority else { return nil }
        let cached = [AutomationInventoryFilter.all, .active, .paused].compactMap { authority.cachedInventory(for: $0)?.items }
        var seen = Set<String>()
        let items = cached.joined().filter { item in
            guard let link = item.chat, link.threadID == threadID, seen.insert(item.id).inserted else { return false }
            return automationExecutionHost(link.gatewayHost)?.id == hostID
        }
        guard let link = items.first?.chat else { return nil }
        return LinkedAutomations(authority: authority, link: link, following: items.filter { $0.chat?.followsChat == true }.count,
                                 adoptable: items.adoptable(linkedTo: link))
    }

    func automationConversation(_ run: AutomationRunDetail) -> ConversationAddress? {
        guard let route = AutomationExecutionRoute(receipt: run.receipt),
              let host = automationExecutionHost(route.host) else { return nil }
        return ConversationAddress(hostID: host.id, threadID: route.threadID)
    }
}

struct LinkedAutomations {
    let authority: AutomationManagement
    let link: AutomationChatLink
    let following: Int
    let adoptable: [AutomationSummary]

    var summary: String {
        let overriding = adoptable.filter { $0.chat?.overridesChat == true }.count
        let attached = adoptable.count - overriding
        return [following > 0 ? "\(following) automation\(following == 1 ? "" : "s") follow\(following == 1 ? "s" : "") this chat" : nil,
                overriding > 0 ? "\(overriding) keep\(overriding == 1 ? "s its" : " their") own model" : nil,
                attached > 0 ? "\(attached) attached" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

enum AutomationNavigationError: LocalizedError {
    case unavailable
    var errorDescription: String? { "The execution host could not be prepared. Refresh its connection before opening this conversation." }
}
