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

    @MainActor static func read(_ models: [ChatTargetModel], known: Set<UUID>) async -> [GeminiHostStatus] {
        await withTaskGroup(of: GeminiHostStatus?.self) { group in
            for model in models {
                let client = model.gatewayClient
                let hostID = model.hostID
                let hostName = model.hostDisplayName
                let wasShown = known.contains(hostID)
                group.addTask {
                    let reading: Reading
                    do {
                        let status = try await model.refreshAntigravityQuota()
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
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .scaledFont(.caption).foregroundStyle(.secondary)
            }
            if let status {
                if let quota = status.quota {
                    if let error = quota.error {
                        Text(error).scaledFont(.caption).foregroundStyle(.secondary)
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
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: ControlMetrics.minimumTarget, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var problem: String? {
        switch row.reading {
        case .reported: break
        case .unreachable: return "Couldn't reach this host"
        case .unreadable: return "Couldn't read this host's status"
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

struct GeminiUsageRows: View {
    let status: AntigravityStatus
    let isStale: Bool

    var body: some View {
        LabeledContent("AI credits", value: status.credits?.remainingCredits.formatted() ?? "Unknown")
            .scaledFont(.subheadline)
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
