import SwiftUI

struct ClaudeUsageRingButton: View {
    var workspace: ChatWorkspaceModel
    let diameter: CGFloat
    private var directory: RouterAccountDirectory { workspace.accountDirectory.router }

    var body: some View {
        let selected = directory.effectiveAccount
        let copilot = directory.state.choice == .copilot ? directory.copilot : nil
        let status = workspace.providerStatus(of: .claude)
        let usageName = copilot == nil ? selected?.label ?? "no account selected" : directory.routeName("copilot", provider: .claude)
        UsageRingButtonShell(
            workspace: workspace,
            mark: copilot == nil ? .provider(.claude) : .copilot,
            rows: copilot?.usageRows(now: .now, failed: directory.error != nil) ?? selected?.usageRows(now: .now) ?? [],
            status: status,
            diameter: diameter,
            tooltip: "Show Claude usage",
            accessibilityLabel: "Claude usage, \(usageName)",
            accessibilityIdentifier: "usage-claude",
            refreshTrigger: .presentingDetails,
            refresh: { await directory.refresh(.claude) }
        ) { onShowAllAccounts in
            ClaudeUsageDetailsView(directory: directory, providerReason: status?.reason, onShowAllAccounts: onShowAllAccounts)
        }
    }
}

struct ClaudeUsageDetailsView: View {
    var directory: RouterAccountDirectory
    let providerReason: String?
    let onShowAllAccounts: () -> Void
    @InterfaceScaledMetric(relativeTo: .headline) private var markSize = 18

    private func exhaustionNotice(_ choice: ClaudeModelAutomaticChoice) -> String {
        let reason = "\(choice.title) is used up on every account"
        return choice.availableAt.map { "\(reason) until \(usageReturnTime($0))" } ?? reason
    }

    private func menuTitle(_ account: ClaudeRouterAccount) -> String {
        let marks = directory.state.list?.automaticMarks(for: account.id) ?? []
        return ([account.menuTitle(now: .now)] + marks).joined(separator: " · ")
    }

    private var selection: Binding<ClaudeChoice?> {
        Binding(get: { directory.state.choice }, set: { choice in
            guard let choice else { return }
            Task { await directory.select(.claude(choice)) }
        })
    }

    private var title: String {
        switch directory.state.choice {
        case .automatic?, nil: "Automatic"
        case .account?: directory.effectiveAccount?.label ?? "Choose Account"
        case .route(let route)?: directory.routeName(route, provider: .claude)
        }
    }

    private var copilot: CopilotRouterAccount? { directory.state.choice == .copilot ? directory.copilot : nil }

    var body: some View {
        UsagePopover {
            AppMenu(trigger: .icon) {
                Picker("Account", selection: selection.nativeSelectionFeedback()) {
                    Text("Automatic").tag(ClaudeChoice?.some(.automatic))
                    ForEach(directory.accounts) { account in
                        Text(menuTitle(account)).tag(ClaudeChoice?.some(.account(account.id)))
                    }
                    ForEach(directory.state.claudeRoutes, id: \.self) { route in
                        Group {
                            if route == "copilot", let copilot = directory.copilot {
                                Label(copilot.menuTitle(named: directory.routeName(route, provider: .claude)), image: "CopilotMark")
                            } else {
                                Text(directory.routeName(route, provider: .claude))
                            }
                        }
                        .tag(ClaudeChoice?.some(.route(route)))
                    }
                    if case .route(let active)? = directory.state.choice, !directory.state.claudeRoutes.contains(active) {
                        Text(directory.routeName(active, provider: .claude)).tag(ClaudeChoice?.some(.route(active))).disabled(true)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .disabled(!directory.canSelect)
                Section { Button("All Accounts", systemImage: "person.2", action: onShowAllAccounts) }
            } label: {
                HStack(spacing: 8) {
                    let mark: UsageMark = copilot == nil ? .provider(.claude) : .copilot
                    Image(mark.image)
                        .resizable().scaledToFit().foregroundStyle(mark.style)
                        .frame(width: markSize, height: markSize)
                    Text(title)
                        .scaledFont(.headline).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.up.chevron.down")
                        .scaledFont(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: ControlMetrics.minimumTarget)
                .contentShape(.rect)
            }
            .accessibilityLabel("Claude account")
            .accessibilityValue(directory.state.choice == nil ? "None selected" : title)
            if let providerReason {
                ProviderWarningLabel(text: providerReason).scaledFont(.footnote)
            }
            if let error = directory.error {
                Text(usageFailure(error, observedAt: directory.effectiveAccount?.observedAt)).scaledFont(.footnote).foregroundStyle(.secondary)
            }
            if let copilot {
                UsageDetailsContent(rows: copilot.usageRows(now: .now, failed: directory.error != nil), notice: copilot.notice, isLoading: directory.isRefreshing)
            } else if case .route(let route)? = directory.state.choice, route != "anthropic" {
                UsageDetailsContent(rows: [], notice: "Usage unavailable", isLoading: directory.isRefreshing)
            } else if let list = directory.state.list, list.accounts.count > 1,
                      directory.state.choice == .automatic || directory.state.choice == .route("anthropic"),
                      list.models != nil {
                UsageComparison(accounts: list.accounts.map { account in
                    UsageComparison.Account(account, marks: list.automaticMarks(for: account.id))
                })
                ForEach((list.models ?? []).filter { $0.automatic == nil }.sorted { $0.model < $1.model }, id: \.model) { choice in
                    Text(exhaustionNotice(choice))
                        .scaledFont(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                UsageDetailsContent(rows: directory.effectiveAccount?.usageRows(now: .now) ?? [],
                                    notice: directory.effectiveAccount?.notice, isLoading: directory.isRefreshing)
                AccountResetCount(resets: directory.effectiveAccount?.resets, isStale: directory.effectiveAccount?.resets?.isStale(now: .now) != false)
            }
        }
    }
}

struct ClaudeAccountSummaryRow: View {
    var directory: RouterAccountDirectory
    let account: ClaudeRouterAccount
    let onDetails: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 4) {
                Button {
                    HapticService.shared.play(.selection)
                    Task { await directory.select(.claude(.account(account.id))) }
                } label: {
                    HStack(spacing: 10) {
                        RadioMark(isSelected: isSelected)
                        UsageAccountName(title: account.label, verified: account.cyberVerified == true).scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        let marks = directory.state.list?.automaticMarks(for: account.id) ?? []
                        if !marks.isEmpty {
                            Text(marks.joined(separator: " · ")).scaledFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: ControlMetrics.minimumTarget)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(!directory.canSelect)
                .accessibilityValue(isSelected ? "Selected" : "Not selected")
                .accessibilityIdentifier("select-claude-account-\(account.id)")
                Button(action: onDetails) {
                    Image(systemName: "info.circle")
                        .scaledFrame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Usage details for \(account.label)")
                .tooltip("Show usage details")
            }
            Text([account.planTitle, account.shared ? "Shared" : nil, account.availabilityText].compactMap { $0 }.joined(separator: " · "))
                .scaledFont(.caption).foregroundStyle(.secondary).padding(.leading, 32)
            UsageDetailsContent(rows: account.usageRows(now: .now), notice: directory.error.map { usageFailure($0, observedAt: account.observedAt) } ?? account.notice, isLoading: directory.isRefreshing)
                .padding(.leading, 32)
            AccountResetCount(resets: account.resets, isStale: account.resets?.isStale(now: .now) != false).padding(.leading, 32)
        }
        .padding(.vertical, 6)
    }

    private var isSelected: Bool { directory.state.choice == .account(account.id) }
}

struct CopilotAccountSummaryRow: View {
    var directory: RouterAccountDirectory
    let account: CopilotRouterAccount

    var body: some View {
        let title = directory.routeName("copilot", provider: .claude)
        VStack(alignment: .leading, spacing: 10) {
            Button {
                HapticService.shared.play(.selection)
                Task { await directory.select(.claude(.copilot)) }
            } label: {
                HStack(spacing: 10) {
                    RadioMark(isSelected: isSelected)
                    Image("CopilotMark").resizable().scaledToFit().scaledFrame(width: 16, height: 16)
                    Text(title).scaledFont(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: ControlMetrics.minimumTarget)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!directory.canSelect)
            .accessibilityLabel("\(title), \(account.label)")
            .accessibilityValue(isSelected ? "Selected" : "Not selected")
            .accessibilityIdentifier("select-claude-copilot")
            Text([account.label, account.plan.capitalized, account.availabilityText].joined(separator: " · "))
                .scaledFont(.caption).foregroundStyle(.secondary).padding(.leading, 32)
            UsageDetailsContent(rows: account.usageRows(now: .now, failed: directory.error != nil), notice: directory.error ?? account.notice, isLoading: directory.isRefreshing)
                .padding(.leading, 32)
        }
        .padding(.vertical, 6)
    }

    private var isSelected: Bool { directory.state.choice == .copilot }
}

struct RadioMark: View {
    let isSelected: Bool

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
    }
}

struct ClaudeAccountDetailView: View {
    var directory: RouterAccountDirectory
    let accountID: String

    var body: some View {
        List {
            if let account = directory.accounts.first(where: { $0.id == accountID }) {
                Section {
                    Text(account.label).scaledFont(.headline).textSelection(.enabled)
                    Text([account.planTitle, account.shared ? "Shared" : nil, account.availabilityText]
                        .compactMap { $0 }.joined(separator: " · "))
                        .scaledFont(.subheadline).foregroundStyle(.secondary)
                }
                Section("Allowance remaining") {
                    UsageDetailsContent(rows: account.usageRows(now: .now), notice: directory.error.map { usageFailure($0, observedAt: account.observedAt) } ?? account.notice, isLoading: directory.isRefreshing)
                }
                Section("Usage resets") {
                    AccountResetOffersView(resets: account.resets, accountName: account.label,
                        redemption: directory.resetRedemptions.states[account.id],
                        isEnabled: directory.resetRedemptions.isRestored,
                        isStale: account.resets?.isStale(now: .now) != false,
                        error: directory.resetRedemptions.error,
                        onUse: { offer in Task { await directory.redeemReset(accountID: account.id, offer: offer) } },
                        onRetry: { Task { await directory.retryReset(accountID: account.id) } },
                        onForget: { Task { await directory.resetRedemptions.forget(accountID: account.id) } })
                }
            } else {
                ContentUnavailableView("Account unavailable", systemImage: "person.crop.circle.badge.exclamationmark")
                if let state = directory.resetRedemptions.states[accountID], let attempt = state.attempt {
                    AccountResetAttemptView(accountName: attempt.accountName, redemption: state,
                        isEnabled: directory.resetRedemptions.isRestored,
                        onRetry: { Task { await directory.retryReset(accountID: accountID) } },
                        onForget: { Task { await directory.resetRedemptions.forget(accountID: accountID) } })
                }
            }
        }
        .navigationTitle("Account details")
        .inlineNavigationTitle()
        .accountRefresh { await directory.refresh(.claude) }
        .task { await directory.refresh(.cached) }
    }
}
