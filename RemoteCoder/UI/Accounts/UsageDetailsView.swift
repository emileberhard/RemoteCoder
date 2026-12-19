import SwiftUI

extension AgentProvider {
    var markImage: String {
        switch self {
        case .codex: "CodexMark"
        case .claude: "ClaudeMark"
        case .antigravity: "AntigravityMark"
        }
    }

    var brandColor: Color {
        switch self {
        case .claude:
            Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255)
        case .codex:
            Color(red: 0x7A / 255, green: 0x9D / 255, blue: 0xFF / 255)
        case .antigravity:
            Color(red: 0x4C / 255, green: 0x8D / 255, blue: 0xF6 / 255)
        }
    }

    var markStyle: AnyShapeStyle {
        switch self {
        case .claude, .antigravity:
            AnyShapeStyle(brandColor)
        case .codex:
            AnyShapeStyle(LinearGradient(
                colors: [
                    Color(red: 0xF4 / 255, green: 0xF6 / 255, blue: 0xFF / 255),
                    Color(red: 0xC4 / 255, green: 0xD3 / 255, blue: 0xFF / 255),
                    brandColor,
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
        }
    }
}

struct UsageMark {
    let image: String
    let style: AnyShapeStyle

    static func provider(_ provider: AgentProvider) -> UsageMark {
        UsageMark(image: provider.markImage, style: provider.markStyle)
    }

    static let copilot = UsageMark(image: "CopilotMark", style: AnyShapeStyle(.primary))
}

struct UsageRingsControl: View {
    private static let diameters: [CGFloat] = [36, 32, 29, 26, 23, 20]

    var workspace: ChatWorkspaceModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Self.diameters, id: \.self) { diameter in
                HStack(spacing: 0) {
                    ClaudeUsageRingButton(workspace: workspace, diameter: diameter)
                    UsageRingButton(workspace: workspace, diameter: diameter)
                    GeminiUsageRingButton(workspace: workspace, diameter: diameter)
                }
                .appGlass(in: .capsule, interactive: true)
            }
            Color.clear.frame(width: 0, height: 0)
        }
    }
}

struct UsageRingButton: View {
    var workspace: ChatWorkspaceModel
    let diameter: CGFloat

    var body: some View {
        let hosted = workspace.automaticCodexAccount
        let account = hosted ?? workspace.codexAccount
        let router = workspace.accountDirectory.router
        let route = router.state.codexRoute
        let copilot = route == "copilot" ? router.copilot : nil
        let external = route.flatMap { ($0 == "subscription" || $0 == "chatgpt") ? nil : router.routeName($0, provider: .codex) }
        let automatic = hosted == nil ? router.state.list?.automaticCodexAccount : nil
        let rows = external == nil ? automatic?.usageRows(now: .now) ?? account?.sample.usageRows ?? [] : copilot?.usageRows(now: .now, failed: router.error != nil) ?? []
        UsageRingButtonShell(
            workspace: workspace,
            mark: copilot == nil ? .provider(.codex) : .copilot,
            rows: rows,
            status: workspace.providerStatus(of: .codex),
            diameter: diameter,
            tooltip: "Show Codex usage",
            accessibilityLabel: "Codex usage, \(external ?? automatic?.label ?? account?.title ?? "no account selected")",
            accessibilityIdentifier: "usage-codex",
            refreshTrigger: .showingUsage,
            refresh: {
                if copilot != nil { await router.refresh(.claude) }
                else { await workspace.accountDirectory.refreshCodex(interactive: true) }
            }
        ) { onShowAllAccounts in
            UsageDetailsView(workspace: workspace, onShowAllAccounts: onShowAllAccounts)
        }
    }
}

struct GeminiUsageRingButton: View {
    var workspace: ChatWorkspaceModel
    let diameter: CGFloat

    private var host: ChatTargetModel? {
        workspace.models
            .filter { $0.antigravityStatus?.enabled == true && $0.antigravityStatus?.quota != nil }
            .max { ($0.antigravityStatus?.quota?.observedAt ?? 0) < ($1.antigravityStatus?.quota?.observedAt ?? 0) }
    }

    var body: some View {
        if let host, let status = host.antigravityStatus {
            GeminiQuotaTimeline(status: status, isStale: host.quotaRefreshError != nil) { rows in
                UsageRingButtonShell(
                    workspace: workspace,
                    mark: .provider(.antigravity),
                    rows: rows,
                    status: status.providerStatus,
                    diameter: diameter,
                    tooltip: "Show Gemini usage",
                    accessibilityLabel: "Gemini usage, \(status.plan ?? host.hostDisplayName)",
                    accessibilityIdentifier: "usage-gemini",
                    refreshTrigger: .showingUsage,
                    refresh: { _ = try? await host.refreshAntigravityQuota(interactive: true) }
                ) { onShowAllAccounts in
                    GeminiUsageDetailsView(host: host, onShowAllAccounts: onShowAllAccounts)
                }
            }
        }
    }
}

struct GeminiUsageDetailsView: View {
    var host: ChatTargetModel
    let onShowAllAccounts: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: onShowAllAccounts) {
                Label(["Gemini", host.antigravityStatus?.plan].compactMap { $0 }.joined(separator: " · "), systemImage: "person.2")
                    .scaledFont(.headline)
            }
            .buttonStyle(.plain)
            if let reason = host.antigravityStatus?.providerStatus?.reason {
                ProviderWarningLabel(text: reason).scaledFont(.footnote)
            }
            if let status = host.antigravityStatus {
                if let notice = host.quotaRefreshError ?? status.quota?.error ?? (status.quota?.windows == nil && status.providerStatus == nil ? "Not checked yet" : nil) {
                    Text(usageFailure(notice, observedAt: status.quota?.observedAt))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                GeminiUsageRows(status: status, isStale: host.quotaRefreshError != nil)
            }
        }
        .padding([.horizontal, .bottom], 16)
        .padding(.top, 6)
        .frame(idealWidth: dynamicTypeSize.isAccessibilitySize ? nil : 280,
               maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 280)
    }
}

extension AntigravityStatus {
    var providerStatus: ProviderStatus? {
        health == .unavailable ? .unavailable(reason: error ?? "Unavailable") : nil
    }
}

struct UsageRingButtonShell<Details: View>: View {
    enum RefreshTrigger { case showingUsage, presentingDetails }

    var workspace: ChatWorkspaceModel
    let mark: UsageMark
    let rows: [CodexUsageLimitRow]
    let status: ProviderStatus?
    let diameter: CGFloat
    let tooltip: LocalizedStringKey
    let accessibilityLabel: LocalizedStringKey
    let accessibilityIdentifier: String
    let refreshTrigger: RefreshTrigger
    let refresh: @MainActor () async -> Void
    @ViewBuilder let details: (_ onShowAllAccounts: @escaping () -> Void) -> Details
    @State private var presentation: Presentation?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private enum Presentation {
        case usage, leavingUsageForAccounts, accounts
    }

    var body: some View {
        Button(action: showUsage) {
            UsageRings(mark: mark, rows: rows, status: status, diameter: diameter)
                .padding(4)
                .frame(minHeight: ControlMetrics.minimumTarget)
                .contentShape(.rect)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .iconPress, pressedScale: 0.96, pressedOpacity: 0.9))
        .tooltip(tooltip)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(UsageRings.accessibilityValue(rows: rows, status: status))
        .accessibilityIdentifier(accessibilityIdentifier)
        .contextMenuPreviewShape(Circle())
        .contextMenu {
            Button("Show usage", systemImage: "chart.donut", action: showUsage)
            Button("Refresh usage", systemImage: "arrow.clockwise") {
                Task { await refresh() }
            }
        } preview: {
            details {}
        }
        .popover(isPresented: isPresenting(.usage), arrowEdge: .top) {
            details { presentation = .leavingUsageForAccounts }
                .task {
                    if refreshTrigger == .presentingDetails { await refresh() }
                }
                .onDisappear {
                    if presentation == .leavingUsageForAccounts { presentation = .accounts }
                }
                .presentationCompactAdaptation(horizontal: dynamicTypeSize.isAccessibilitySize ? .sheet : .popover, vertical: .sheet)
                .presentationDetents([.large])
                .presentationSizing(.fitted)
        }
        .accountsOverviewPresentation(isPresented: isPresenting(.accounts), workspace: workspace)
    }

    private func isPresenting(_ target: Presentation) -> Binding<Bool> {
        Binding(
            get: { presentation == target },
            set: { isPresented in
                if !isPresented, presentation == target { presentation = nil }
            }
        )
    }

    private func showUsage() {
        if refreshTrigger == .showingUsage {
            Task { await refresh() }
        }
        presentation = .usage
    }
}

/// Native vector paths keep small rings sharp; only changed values animate.
/// Their colors/labels deliberately differ from HealthKit's Activity rings.
struct UsageRings: View {
    let mark: UsageMark
    let diameter: CGFloat
    private let primary: CodexUsageLimitRow?
    private let fiveHour: CodexUsageLimitRow?
    private let isBroken: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    init(mark: UsageMark, rows: [CodexUsageLimitRow], status: ProviderStatus?, diameter: CGFloat) {
        self.mark = mark
        self.diameter = diameter
        primary = rows.first { $0.kind == .weekly } ?? rows.first { $0.kind == .monthly }
        fiveHour = rows.first { $0.kind == .fiveHour && $0.runOutWarning != nil }
        isBroken = status?.isBroken == true
    }

    static func accessibilityValue(rows: [CodexUsageLimitRow], status: ProviderStatus?) -> String {
        let usage = rows.isEmpty ? "Unavailable" : rows.map(\.ringAccessibilityValue).joined(separator: ". ")
        return status?.reason.map { "\($0). \(usage)" } ?? usage
    }

    var body: some View {
        let style = UsageRing.Style(lineWidth: contrast == .increased ? 4 : 3,
                                    trackOpacity: contrast == .increased ? 0.3 : 0.18,
                                    animation: reduceMotion ? nil : .smooth(duration: 0.35))
        ZStack {
            UsageRing(row: primary, color: primary?.remainingColor ?? .secondary, style: style)
            if let fiveHour, let warning = fiveHour.runOutWarning {
                UsageRing(row: fiveHour, color: fiveHour.isStale ? .secondary : warning.color, style: style)
                    .padding(style.lineWidth + 1)
                    .transition(.opacity)
            }
            Image(mark.image)
                .resizable()
                .scaledToFit()
                .foregroundStyle(mark.style)
                .frame(width: diameter * 0.46, height: diameter * 0.46)
                .opacity(isBroken ? 0.3 : primary.map { $0.isStale ? 0.5 : 1 } ?? 0.5)
        }
        .frame(width: diameter, height: diameter)
        .overlay(alignment: .topTrailing) {
            if isBroken {
                Image(systemName: "exclamationmark.triangle.fill")
                    .resizable()
                    .scaledToFit()
                    .symbolRenderingMode(.multicolor)
                    .frame(width: diameter * 0.42, height: diameter * 0.42)
                    .offset(x: diameter * 0.08, y: -diameter * 0.04)
            }
        }
        .animation(style.animation, value: fiveHour?.runOutWarning)
        .accessibilityHidden(true)
    }
}

private struct UsageRing: View {
    struct Style {
        let lineWidth: CGFloat
        let trackOpacity: Double
        let animation: Animation?
    }

    let row: CodexUsageLimitRow?
    let color: Color
    let style: Style

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(color.opacity(style.trackOpacity), style: StrokeStyle(lineWidth: style.lineWidth, dash: row == nil ? [2, 3] : []))
            if let row {
                Circle()
                    .inset(by: style.lineWidth / 2)
                    .trim(from: 0, to: Double(row.remainingPercent) / 100)
                    .stroke(color, style: StrokeStyle(lineWidth: style.lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .opacity(row.isStale ? 0.5 : 1)
                    .animation(style.animation, value: row.remainingPercent)
            }
        }
    }
}

struct UsagePopover<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ViewThatFits(in: .vertical) {
            panel
            ScrollView { panel }.frame(maxHeight: 620)
        }
        .frame(idealWidth: dynamicTypeSize.isAccessibilitySize ? nil : 280,
               maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 280)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 6) { content }
            .padding([.horizontal, .bottom], 16)
            .padding(.top, 6)
    }
}

struct UsageDetailsView: View {
    var workspace: ChatWorkspaceModel
    let onShowAllAccounts: () -> Void
    private var router: RouterAccountDirectory { workspace.accountDirectory.router }

    var body: some View {
        let hosted = workspace.automaticCodexAccount
        let account = hosted ?? workspace.codexAccount
        let route = router.state.codexRoute
        let copilot = route == "copilot" ? router.copilot : nil
        let external = route.flatMap { ($0 == "subscription" || $0 == "chatgpt") ? nil : router.routeName($0, provider: .codex) }
        let automatic = hosted == nil ? router.state.list?.automaticCodexAccount : nil
        return UsagePopover {
            Button(action: onShowAllAccounts) {
                Label(external ?? automatic?.label ?? account?.title ?? "Codex", systemImage: "person.2")
                    .scaledFont(.headline)
            }
            .buttonStyle(.plain)
            if router.state.codexRoutes.count > 1 {
                CodexRoutePicker(router: router).padding(.vertical, 4)
                if let error = router.error {
                    Text(error).scaledFont(.footnote).foregroundStyle(.secondary)
                }
            }
            if let reason = workspace.providerStatus(of: .codex)?.reason {
                ProviderWarningLabel(text: reason).scaledFont(.footnote)
            }
            if let copilot {
                UsageDetailsContent(rows: copilot.usageRows(now: .now, failed: router.error != nil), notice: router.error ?? copilot.notice, isLoading: router.isRefreshing)
            } else if external != nil {
                UsageDetailsContent(rows: [], notice: "Usage unavailable", isLoading: router.isRefreshing)
            } else if let automatic {
                AccountResetCount(resets: automatic.resets, isStale: automatic.resets?.isStale(now: .now) != false)
                UsageDetailsContent(rows: automatic.usageRows(now: .now),
                    notice: router.error.map { usageFailure($0, observedAt: automatic.observedAt) } ?? automatic.notice,
                    isLoading: router.isRefreshing)
            } else {
                AccountResetCount(resets: account?.sample.resets, isStale: account?.sample.stale ?? false)
                UsageDetailsContent(
                    rows: account?.sample.usageRows ?? [],
                    notice: account?.sample.usageNotice,
                    isLoading: router.isRefreshing || workspace.accountDirectory.hosts.contains(where: \.isRefreshing)
                )
            }
        }
    }
}

struct CodexRoutePicker: View {
    var router: RouterAccountDirectory

    private var selection: Binding<String?> {
        Binding(get: { router.state.codexRoute }, set: { route in
            guard let route else { return }
            Task { await router.select(.codex(route)) }
        })
    }

    var body: some View {
        Picker("Codex runs on", selection: selection.nativeSelectionFeedback()) {
            ForEach(router.state.codexRoutes, id: \.self) { route in
                Text(router.routeName(route, provider: .codex)).tag(Optional(route))
            }
            if let active = router.state.codexRoute, !router.state.codexRoutes.contains(active) {
                Text(router.routeName(active, provider: .codex)).tag(Optional(active)).disabled(true)
            }
        }
        .pickerStyle(.menu)
        .disabled(!router.canSelect)
        .accessibilityIdentifier("codex-route")
    }
}

struct ProviderWarningLabel: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.multicolor)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct UsageDetailsContent: View {
    let rows: [CodexUsageLimitRow]
    let notice: String?
    let isLoading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let notice {
                Text(notice)
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if rows.isEmpty, notice == nil {
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("Usage unavailable").scaledFont(.subheadline).foregroundStyle(.secondary)
                }
            }
            ForEach(rows.sorted { $0.kind.rawValue < $1.kind.rawValue }) { row in UsageLimitRowView(row: row) }
        }
    }
}

struct UsageLimitRowView: View {
    let row: CodexUsageLimitRow
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                title
                value
            } else {
                HStack(alignment: .firstTextBaseline) {
                    title
                    Spacer(minLength: 8)
                    value
                }
            }
            Gauge(value: Double(row.remainingPercent), in: 0...100) { Text(row.title) }
                .gaugeStyle(.accessoryLinearCapacity)
                .labelsHidden()
                .tint(row.remainingColor)
                .opacity(row.isStale ? 0.5 : 1)
                .accessibilityHidden(true)
            if let resetText = row.resetText {
                Text(resetText).scaledFont(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.title) allowance")
        .accessibilityValue("\(row.valueText ?? "\(row.remainingPercent) percent left")\(row.isStale ? ", last known" : ""). \(row.resetText ?? "")")
    }

    private var title: some View {
        Text(row.title).scaledFont(.subheadline)
    }

    private var value: some View {
        Text(row.valueText ?? "\(row.remainingPercent)% left")
            .scaledFont(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(row.remainingColor)
            .contentTransition(.numericText())
    }
}

extension CodexUsageLimitRow {
    var remainingColor: Color {
        if isStale { return .secondary }
        switch remainingPercent {
        case 0...10: return .red
        case 11...25: return Color("UsageLow")
        default: return .primary
        }
    }

    var ringAccessibilityValue: String {
        var value = "\(title): \(remainingPercent) percent left\(isStale ? ", last known" : "")"
        if let runOutWarning {
            let lead = Duration.seconds(runOutWarning.lead).formatted(.units(allowed: [.hours, .minutes], width: .wide, fractionalPart: .hide(rounded: .up)))
            value += ", on pace to run out \(lead) before it resets"
        }
        return value
    }
}

extension UsageRunOutWarning {
    private static let lime = (hue: 80.0, saturation: 0.85, brightness: 0.92)
    private static let orange = (hue: 32.0, saturation: 1.0, brightness: 1.0)
    private static let alert = (hue: 3.0, saturation: 0.82, brightness: 1.0)

    var color: Color {
        let (from, to, fraction) = severity < 0.5
            ? (Self.lime, Self.orange, severity * 2)
            : (Self.orange, Self.alert, (severity - 0.5) * 2)
        func blend(_ start: Double, _ end: Double) -> Double { start + (end - start) * fraction }
        return Color(hue: blend(from.hue, to.hue) / 360,
                     saturation: blend(from.saturation, to.saturation),
                     brightness: blend(from.brightness, to.brightness))
    }
}
