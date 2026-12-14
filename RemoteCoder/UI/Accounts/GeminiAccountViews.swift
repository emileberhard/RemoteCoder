import SwiftUI

struct GeminiHostStatus: Identifiable, Equatable {
    enum Reading: Equatable {
        case reported
        case unreachable
        case unreadable
    }

    let hostID: UUID
    let hostName: String
    let reading: Reading
    var id: UUID { hostID }

    @MainActor static func read(_ models: [ChatTargetModel], known: Set<UUID>, interactive: Bool) async -> [GeminiHostStatus] {
        await withTaskGroup(of: GeminiHostStatus?.self) { group in
            for model in models {
                let client = model.gatewayClient
                let hostID = model.hostID
                let hostName = model.hostDisplayName
                let wasShown = known.contains(hostID)
                group.addTask {
                    let reading: Reading
                    do {
                        let status = try await model.refreshAntigravityQuota(interactive: interactive)
                        guard status.enabled else { return nil }
                        reading = .reported
                    } catch GatewayClient.ClientError.serverError(_, let code?) where code == -32601 || code == -32600 {
                        return nil
                    } catch {
                        let serves = await client.servesAntigravity
                        guard wasShown || serves else { return nil }
                        reading = Self.reading(after: error)
                    }
                    return GeminiHostStatus(hostID: hostID, hostName: hostName, reading: reading)
                }
            }
            var rows: [GeminiHostStatus] = []
            for await row in group { if let row { rows.append(row) } }
            return rows.sorted { $0.hostName.localizedStandardCompare($1.hostName) == .orderedAscending }
        }
    }

    private static func reading(after error: any Error) -> Reading {
        switch error {
        case is DecodingError, is GatewayRPCFailure: .unreadable
        case GatewayClient.ClientError.serverError, GatewayClient.ClientError.invalidMessage,
             GatewayClient.ClientError.invalidResponse: .unreadable
        default: .unreachable
        }
    }
}

struct GeminiAccountRow: View {
    let row: GeminiHostStatus
    let status: AntigravityStatus?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.hostName)
                    .scaledFont(.subheadline.weight(.semibold))
                if let plan = status?.plan {
                    Text(plan).scaledFont(.caption).foregroundStyle(.secondary)
                }
            }
            GeminiAccountDetails(row: row, status: status)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: ControlMetrics.minimumTarget, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct GeminiAccountDetails: View {
    let row: GeminiHostStatus
    let status: AntigravityStatus?

    var body: some View {
        if let problem {
            Label(problem, systemImage: "exclamationmark.triangle")
                .scaledFont(.caption).foregroundStyle(.secondary)
        }
        if let status {
            if let quota = status.quota {
                if let error = quota.error {
                    Text(usageFailure(error, observedAt: quota.observedAt)).scaledFont(.caption).foregroundStyle(.secondary)
                } else if quota.windows == nil, problem == nil {
                    Text("Not checked yet").scaledFont(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Quota not reported")
                    .scaledFont(.caption).foregroundStyle(.secondary)
            }
            GeminiUsageRows(status: status, isStale: row.reading != .reported)
        }
    }

    private var problem: String? {
        switch row.reading {
        case .reported: break
        case .unreachable: return usageFailure("Couldn't reach this host", observedAt: status?.quota?.observedAt)
        case .unreadable: return usageFailure("Couldn't read this host's status", observedAt: status?.quota?.observedAt)
        }
        guard let status else { return "Couldn't reach this host" }
        switch (status.health, status.modelAvailable) {
        case (.ready, true): return nil
        case (.ready, false): return "Model unavailable on this account"
        case (.unavailable, _): return status.error ?? "Unavailable"
        case (.ready, nil), (.unknown, _): return "Not checked yet"
        }
    }
}

struct GeminiRouteChooser: View {
    var directory: RouterAccountDirectory
    let hostID: UUID
    let choices: ConversationProviderChoices
    let account: GeminiHostStatus?
    let status: AntigravityStatus?
    @State private var saving: String?
    @State private var error: String?

    var body: some View {
        ForEach(choices.options(for: .antigravity)) { option in
            let isSelected = (saving ?? choices.geminiRoute) == option.id
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    select(option.id)
                } label: {
                    HStack(spacing: 10) {
                        RadioMark(isSelected: isSelected)
                        Text(option.name).scaledFont(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: ControlMetrics.minimumTarget)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(saving != nil)
                .accessibilityValue(isSelected ? "Selected" : "Not selected")
                .accessibilityIdentifier("select-gemini-\(option.id)")
                Group {
                    if option.id == "subscription", let account {
                        GeminiAccountDetails(row: account, status: status)
                    } else if let budget = option.budget {
                        Text([budget.usageLabel, budget.resetLabel].joined(separator: " · "))
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 32)
            }
            .padding(.vertical, 2)
        }
        if let error {
            Text(error).scaledFont(.footnote).foregroundStyle(.secondary)
        }
    }

    private func select(_ route: String) {
        guard route != choices.geminiRoute else { return }
        HapticService.shared.play(.selection)
        saving = route
        error = nil
        Task { @MainActor in
            defer { saving = nil }
            do {
                try await directory.setGeminiRoute(route, hostID: hostID)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct GeminiUsageRows: View {
    let status: AntigravityStatus
    let isStale: Bool

    var body: some View {
        if status.quota?.windows?.isEmpty == false {
            GeminiQuotaTimeline(status: status, isStale: isStale) { rows in
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(rows.sorted { $0.kind.rawValue < $1.kind.rawValue }) {
                        UsageLimitRowView(row: $0)
                    }
                }
            }
        }
    }
}

struct GeminiQuotaTimeline<Content: View>: View {
    let status: AntigravityStatus
    let isStale: Bool
    @ViewBuilder let content: (_ rows: [CodexUsageLimitRow]) -> Content

    var body: some View {
        TimelineView(.explicit([.now] + status.resetDates + [.distantFuture])) { context in
            content(status.usageRows(now: max(context.date, .now), isStale: isStale))
        }
    }
}
