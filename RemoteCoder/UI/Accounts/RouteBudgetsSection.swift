import SwiftUI

struct RouteBudgetsSection: View {
    let workspace: ChatWorkspaceModel
    @State private var editing: BudgetSelection?

    private struct BudgetSelection: Identifiable {
        let hostID: UUID
        let route: RouteOption
        let budget: RouteBudget
        var id: String { route.id }
    }

    var body: some View {
        let directory = workspace.accountDirectory.router
        if let host = workspace.selectedHostID, let options = directory.conversationProviders[host],
           !options.editableBudgets.isEmpty {
            Section("Route Budgets") {
                ForEach(options.editableBudgets) { route in
                    if let budget = route.budget {
                        Button {
                            editing = BudgetSelection(hostID: host, route: route, budget: budget)
                        } label: {
                            LabeledContent(route.name, value: budget.usageLabel)
                        }
                    }
                }
            }
            .sheet(item: $editing) { selection in
                RouteBudgetEditor(name: selection.route.name, budget: selection.budget) { limit in
                    try await directory.setMonthlyBudget(limit, route: selection.route.id, hostID: selection.hostID)
                }
            }
        }
    }
}

private struct RouteBudgetEditor: View {
    let name: String
    let budget: RouteBudget
    let save: (Double) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var amount = ""
    @State private var isSaving = false
    @State private var error: String?

    private var limit: Double? {
        guard let value = try? Double(amount, format: .number), value.isFinite, value > 0 else { return nil }
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("USD per month", text: $amount)
                #if os(iOS)
                    .keyboardType(.decimalPad)
                #endif
                Text(budget.usageLabel).foregroundStyle(.secondary)
                Text(budget.resetLabel).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let limit else { return }
                        isSaving = true
                        error = nil
                        Task { @MainActor in
                            defer { isSaving = false }
                            do {
                                try await save(limit)
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                    .disabled(isSaving || limit == nil || limit == budget.limitUsd)
                }
            }
            .onAppear { amount = budget.limitUsd.formatted(.number.grouping(.never).precision(.fractionLength(0...8))) }
            #if os(macOS)
            .frame(minWidth: 350, minHeight: 230)
            #endif
        }
        .interactiveDismissDisabled(isSaving)
    }
}

extension RouteBudget {
    var usageLabel: String {
        let dollars = FloatingPointFormatStyle<Double>.Currency(code: "USD")
        let used = usedUsd.map { $0.formatted(dollars) } ?? "Unknown"
        return "\(used) / \(limitUsd.formatted(dollars)) used"
    }

    var resetLabel: String {
        let date = (try? Date.ISO8601FormatStyle().parse(resetsAt))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(resetsAt))
        return "Resets \(date?.formatted(date: .abbreviated, time: .shortened) ?? resetsAt)"
    }
}

extension RouteOption {
    func details(showsGeminiUsage: Bool) -> [String] {
        if let budget { return [budget.usageLabel, budget.resetLabel] }
        guard showsGeminiUsage else { return [] }
        return (quota ?? []).map { "\($0.label) · \($0.remainingPercent)% left" }
            + ["AI credits \(credits?.remainingCredits.formatted() ?? "unknown")"]
    }
}
