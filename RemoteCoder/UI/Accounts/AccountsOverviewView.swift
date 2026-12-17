import SwiftUI

extension View {
    func accountRefresh(_ action: @escaping @MainActor @Sendable () async -> Void) -> some View {
        #if os(macOS)
        toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await action() } }
        }
        #else
        refreshable { await action() }
        #endif
    }
}

/// All subscriptions share one overview; physical hosts remain separate execution choices.
struct AccountsOverviewView: View {
    @Bindable var workspace: ChatWorkspaceModel
    @State private var detailAccountID: String?
    @State private var detailClaudeAccountID: String?
    @State private var renaming: Rename?
    @State private var nameDraft = ""
    @State private var gemini: [GeminiHostStatus] = []
    @State private var geminiRead = 0
    private var names: AccountNameStore { workspace.accountDirectory.names }
    private var router: RouterAccountDirectory { workspace.accountDirectory.router }
    private var codexGroups: [AccountDirectory.AccountGroup] {
        workspace.accountDirectory.groups.filter { $0.provider == .codex }
    }
    private var otherCodexAccounts: [ClaudeRouterAccount] {
        let workspaces = Set(codexGroups.compactMap { $0.sample.identity?.workspace })
        return (router.state.list?.codexAccounts ?? []).filter { !workspaces.contains($0.id) }
    }
    private var geminiDefault: (host: UUID, choices: ConversationProviderChoices)? {
        guard let host = workspace.selectedHostID, let choices = router.conversationProviders[host],
              choices.geminiRoute != nil else { return nil }
        return (host, choices)
    }

    private struct Rename: Identifiable {
        let provider: AgentProvider
        let identity: ProviderAccountIdentity
        var id: String { provider.groupID(for: identity) }
    }

    var body: some View {
        List {
            if !router.accounts.isEmpty {
                Section("Claude") {
                    Button {
                        HapticService.shared.play(.selection)
                        Task { await router.select(.claude(.automatic)) }
                    } label: {
                        Label("Automatic", systemImage: router.state.choice == .automatic ? "checkmark.circle.fill" : "circle")
                    }
                    .disabled(!router.canSelect)
                    ForEach(router.accounts) { account in
                        ClaudeAccountSummaryRow(directory: router, account: account,
                                                onDetails: { detailClaudeAccountID = account.id })
                    }
                    ForEach(router.state.claudeRoutes, id: \.self) { route in
                        if route == "copilot", let copilot = router.copilot {
                            CopilotAccountSummaryRow(directory: router, account: copilot)
                        } else {
                            Button {
                                HapticService.shared.play(.selection)
                                Task { await router.select(.claude(.route(route))) }
                            } label: {
                                Label(router.routeName(route, provider: .claude), systemImage: router.state.choice == .route(route) ? "checkmark.circle.fill" : "circle")
                            }
                            .disabled(!router.canSelect)
                        }
                    }
                }
            }
            if let error = router.error {
                Section { Text(error).scaledFont(.footnote).foregroundStyle(.secondary) }
            }
            if let error = router.state.list?.codexInventoryError, codexGroups.isEmpty && otherCodexAccounts.isEmpty {
                Section { Text(error).scaledFont(.footnote).foregroundStyle(.secondary) }
            }
            if !codexGroups.isEmpty || !otherCodexAccounts.isEmpty {
                Section {
                    if router.state.codexRoutes.count > 1 {
                        CodexRoutePicker(router: router)
                    }
                    ForEach(codexGroups) { group in
                        AccountSummaryRow(
                            group: group,
                            isAutomatic: router.state.list?.codexAutomatic.map { $0 == group.sample.identity?.workspace } ?? false,
                            onDetails: { detailAccountID = group.id }
                        )
                        .contextMenu {
                            if let identity = group.sample.identity {
                                Button("Rename", systemImage: "pencil") {
                                    nameDraft = names.nickname(provider: group.provider, identity: identity) ?? ""
                                    renaming = Rename(provider: group.provider, identity: identity)
                                }
                            }
                        }
                    }
                    ForEach(otherCodexAccounts) { account in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(account.label).scaledFont(.subheadline.weight(.semibold))
                            Text(accountCaption(plan: account.planTitle, isAutomatic: account.id == router.state.list?.codexAutomatic))
                                .scaledFont(.caption).foregroundStyle(.secondary)
                            UsageDetailsContent(rows: account.usageRows(now: .now),
                                notice: router.error.map { usageFailure($0, observedAt: account.observedAt) } ?? account.notice,
                                isLoading: router.isRefreshing)
                            AccountResetCount(resets: account.resets, isStale: account.resets?.isStale(now: .now) != false)
                        }
                        .padding(.vertical, 6)
                    }
                } header: {
                    HStack {
                        Text(AgentProvider.codex.displayName)
                        Spacer()
                        Text("Remaining").textCase(nil)
                    }
                }
            }
            if !gemini.isEmpty || geminiDefault != nil {
                Section("Gemini") {
                    if let geminiDefault {
                        GeminiRouteChooser(directory: router, hostID: geminiDefault.host, choices: geminiDefault.choices,
                                           account: gemini.first { $0.hostID == geminiDefault.host },
                                           status: workspace.model(for: geminiDefault.host)?.antigravityStatus)
                    }
                    ForEach(gemini.filter { $0.hostID != geminiDefault?.host }) {
                        GeminiAccountRow(row: $0, status: workspace.model(for: $0.hostID)?.antigravityStatus)
                    }
                }
            }
            RouteBudgetsSection(workspace: workspace)
            OrphanedAccountResetsView(redemptions: workspace.accountDirectory.resetRedemptions,
                accountIDs: Set(workspace.accountDirectory.groups.map(\.id)),
                onRetry: { id in Task { await workspace.accountDirectory.retryReset(groupID: id) } })
            OrphanedAccountResetsView(redemptions: router.resetRedemptions,
                accountIDs: Set(router.accounts.map(\.id)),
                onRetry: { id in Task { await router.retryReset(accountID: id) } })
            if codexGroups.isEmpty, otherCodexAccounts.isEmpty, router.accounts.isEmpty, gemini.isEmpty {
                Section {
                    if workspace.accountDirectory.hosts.contains(where: \.isRefreshing) {
                        ProgressView("Loading accounts…")
                    } else {
                        ContentUnavailableView("No accounts", systemImage: "person.crop.circle",
                                               description: Text("Accounts are managed in llm-router."))
                    }
                }
            }
            if workspace.accountDirectory.hasUsageFailure {
                Section {
                    Label("Some accounts couldn't be updated.", systemImage: "exclamationmark.triangle")
                        .scaledFont(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Accounts & Usage")
        .inlineNavigationTitle()
        .accountRefresh { await refresh(interactive: true) }
        .task { await refresh(interactive: false) }
        .navigationDestination(item: $detailAccountID) { id in
            AccountUsageDetailView(workspace: workspace, accountID: id)
        }
        .navigationDestination(item: $detailClaudeAccountID) { id in
            ClaudeAccountDetailView(directory: router, accountID: id)
        }
        .alert("Rename account", item: $renaming) { target in
            TextField(names.defaultName(provider: target.provider, identity: target.identity), text: $nameDraft)
            Button("Save") {
                names.rename(provider: target.provider, identity: target.identity, to: nameDraft)
                HapticService.shared.play(.commit)
            }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("Leave empty to show \(names.defaultName(provider: target.provider, identity: target.identity)).")
        }
    }

    private func refresh(interactive: Bool) async {
        let directory = workspace.accountDirectory
        async let accounts: Void = directory.refresh(interactive: interactive)
        async let routeOptions: Void = router.refreshConversationProviders()
        geminiRead += 1
        let read = geminiRead
        let rows = await GeminiHostStatus.read(workspace.models, known: Set(gemini.map(\.hostID)), interactive: interactive)
        if read == geminiRead { gemini = rows }
        await accounts
        await routeOptions
    }
}

private func accountCaption(plan: String?, isAutomatic: Bool) -> String {
    [plan, isAutomatic ? "Automatic" : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
}

struct AccountSummaryRow: View {
    let group: AccountDirectory.AccountGroup
    let isAutomatic: Bool
    let onDetails: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: onDetails) { title }
                .buttonStyle(.plain)
            if group.provider == .codex {
                usage
            } else if let reason = group.sample.notReadyReason {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .scaledFont(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var usage: some View {
        let columns = dynamicTypeSize.isAccessibilitySize ? 1 : 2
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: columns), alignment: .leading, spacing: 10) {
            ForEach([UsageWindowKind.fiveHour, .weekly], id: \.self) { kind in
                let row = group.sample.usageRows.first { $0.kind == kind }
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.label).scaledFont(.caption).foregroundStyle(.secondary)
                    Text(row.map { "\($0.remainingPercent)%" } ?? "—")
                        .scaledFont(.title3.weight(.semibold).monospacedDigit())
                        .foregroundStyle(row?.remainingColor ?? .secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(kind.label)
                .accessibilityValue(row.map { "\($0.remainingPercent) percent remaining\($0.isStale ? ", last known" : "")" } ?? "Not reported")
            }
        }
        if let notice = group.sample.usageNotice {
            Text(notice)
                .scaledFont(.caption).foregroundStyle(.secondary)
        }
        AccountResetCount(resets: group.sample.resets, isStale: group.sample.stale)
    }

    private var title: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(group.title)
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                let caption = accountCaption(plan: group.sample.plan?.capitalized, isAutomatic: isAutomatic)
                if !caption.isEmpty {
                    Text(caption).scaledFont(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: ControlMetrics.minimumTarget, alignment: .leading)
        .contentShape(.rect)
    }
}

struct AccountUsageDetailView: View {
    @Bindable var workspace: ChatWorkspaceModel
    let accountID: String

    var body: some View {
        List {
            if let group = workspace.accountDirectory.groups.first(where: { $0.id == accountID }) {
                Section {
                    Text(group.title).scaledFont(.headline).textSelection(.enabled)
                    Text(group.sample.usageStatus).scaledFont(.subheadline).foregroundStyle(.secondary)
                }
                Section("Allowance remaining") {
                    UsageDetailsContent(rows: group.sample.usageRows, notice: nil, isLoading: false)
                }
                Section("Usage resets") {
                    AccountResetOffersView(resets: group.sample.resets, accountName: group.title,
                        redemption: workspace.accountDirectory.resetRedemptions.states[group.id],
                        isEnabled: workspace.accountDirectory.resetRedemptions.isRestored,
                        isStale: group.sample.stale,
                        error: workspace.accountDirectory.resetRedemptions.error,
                        onUse: { offer in Task { await workspace.accountDirectory.redeemReset(groupID: group.id, offer: offer) } },
                        onRetry: { Task { await workspace.accountDirectory.retryReset(groupID: group.id) } },
                        onForget: { Task { await workspace.accountDirectory.resetRedemptions.forget(accountID: group.id) } })
                }
            } else {
                ContentUnavailableView("Account unavailable", systemImage: "person.crop.circle.badge.exclamationmark")
                if let state = workspace.accountDirectory.resetRedemptions.states[accountID], let attempt = state.attempt {
                    AccountResetAttemptView(accountName: attempt.accountName, redemption: state,
                        isEnabled: workspace.accountDirectory.resetRedemptions.isRestored,
                        onRetry: { Task { await workspace.accountDirectory.retryReset(groupID: accountID) } },
                        onForget: { Task { await workspace.accountDirectory.resetRedemptions.forget(accountID: accountID) } })
                }
            }
        }
        .navigationTitle("Account details")
        .inlineNavigationTitle()
        .accountRefresh { await workspace.accountDirectory.refreshCodex(interactive: true) }
    }
}
