import SwiftUI

struct BudgetOverviewResponse: Codable {
    let capitalKopecks: Decimal
    let unallocatedKopecks: Decimal
    let availableToAllocateKopecks: Decimal
    let fundingShortfallKopecks: Decimal
    let budgets: [BudgetSummary]
    let familyReserveKopecks: Decimal?
    var allocatableCapital: Decimal { capitalKopecks - (familyReserveKopecks ?? 0) }
}

struct BudgetSummary: Codable, Identifiable {
    let id: UUID
    let name: String
    let balanceKopecks: Decimal
    let deficitKopecks: Decimal
}

struct BudgetCategory: Codable, Identifiable {
    let id: UUID
    let name: String
    let parentId: UUID?
}

struct BudgetCatalog: Codable {
    let overview: BudgetOverviewResponse
    let categories: [BudgetCategory]

    func categoryPath(for category: BudgetCategory) -> String {
        var path = [category.name]
        var visited = Set([category.id])
        var parentID = category.parentId
        while let id = parentID, let parent = categories.first(where: { $0.id == id }), visited.insert(id).inserted {
            path.insert(parent.name, at: 0)
            parentID = parent.parentId
        }
        return path.joined(separator: " › ")
    }

    func sourceName(_ id: UUID?) -> String {
        guard let id else { return "Нераспределённое" }
        return overview.budgets.first(where: { $0.id == id })?.name ?? "Бюджет"
    }
}

private struct Coverage: Decodable {
    struct Source: Decodable, Identifiable {
        let fromBudgetId: UUID?
        let upToKopecks: Decimal
        var id: UUID? { fromBudgetId }
    }

    let sources: [Source]
}

private enum BudgetSheet: Identifiable {
    case definition(category: Bool)
    case move(target: UUID?)
    case cover(BudgetSummary)

    var id: String {
        switch self {
        case .definition(let category): category ? "category" : "budget"
        case .move: "move"
        case .cover: "cover"
        }
    }
}

struct BudgetsView: View {
    let ledger: OfflineLedger
    let session: MobileSession
    let scope: LedgerScope
    @Environment(\.colorScheme) private var scheme
    @State private var sheet: BudgetSheet?
    @State private var offline = false
    @State private var refresh = 0

    var body: some View {
        let colors = FinanceColors(scheme)
        if let catalog = ledger.budgetCatalog {
            FinanceCard {
                VStack(alignment: .leading, spacing: 10) {
                    metric("Свободно для выделения", catalog.overview.availableToAllocateKopecks)
                        .accessibilityIdentifier("budget-available")
                    metric("Нераспределённый остаток", catalog.overview.unallocatedKopecks)
                    metric("Капитал", catalog.overview.capitalKopecks)
                        .accessibilityIdentifier("budget-capital")
                    if catalog.overview.fundingShortfallKopecks > 0 {
                        metric("Недостаток обеспечения", catalog.overview.fundingShortfallKopecks)
                            .foregroundStyle(colors.error)
                    }
                }
            }
            HStack {
                Button("Новый бюджет", systemImage: "plus") { sheet = .definition(category: false) }
                    .accessibilityIdentifier("budget-create")
                Spacer()
                if !catalog.overview.budgets.isEmpty {
                    Button("Перенос", systemImage: "arrow.left.arrow.right") { sheet = .move(target: nil) }
                }
            }
            ForEach(catalog.overview.budgets) { budget in
                FinanceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(budget.name).font(.headline)
                            Spacer()
                            Text(RubleAmount.label(budget.balanceKopecks)).font(.headline.monospacedDigit())
                                .accessibilityIdentifier("budget-balance-\(budget.name)")
                        }
                        if budget.deficitKopecks > 0 {
                            Text("Дефицит \(RubleAmount.label(budget.deficitKopecks))")
                                .foregroundStyle(colors.error)
                                .accessibilityIdentifier("budget-deficit")
                            Button("Покрыть дефицит") { sheet = .cover(budget) }
                                .accessibilityIdentifier("budget-cover")
                        } else {
                            Button("Выделить") { sheet = .move(target: budget.id) }
                                .accessibilityIdentifier("budget-allocate-\(budget.name)")
                        }
                    }
                }
            }
            FinanceCard {
                DisclosureGroup("Категории") {
                    ForEach(catalog.categories) { category in
                        Text(catalog.categoryPath(for: category)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button("Новая категория") { sheet = .definition(category: true) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            IncomeSettings(ledger: ledger, scope: scope, session: session, catalog: catalog)
        } else if !offline {
            ProgressView("Загрузка бюджетов")
        }

        if offline {
            FinanceCard {
                VStack(alignment: .leading) {
                    Text(ledger.budgetCatalog == nil ? "Не удалось загрузить бюджеты." : "Показаны сохранённые остатки.")
                    Button("Обновить") { refresh += 1 }
                }
            }
        }
        let pending = ledger.operations.filter { $0.isBudgetCommand && $0.delivery != DeliveryStatus.server.rawValue }
        if !pending.isEmpty {
            FinanceCard {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(pending, id: \.commandID) { operation in
                        let label = DeliveryStatus(rawValue: operation.delivery)?.title ?? "Конфликт"
                        LabeledContent(operation.title, value: label)
                    }
                }
            }
        }
        Color.clear.frame(height: 0)
            .task(id: [ledger.budgetChanges, refresh]) {
                do {
                    try await ledger.refreshBudgetCatalog(scope, session: session)
                    try await ledger.refreshIncome(scope, session: session)
                    offline = false
                } catch {
                    if !Task.isCancelled { offline = true }
                }
            }
            .sheet(item: $sheet) { action in
                if let catalog = ledger.budgetCatalog {
                    switch action {
                    case .definition(let category):
                        BudgetDefinitionForm(ledger: ledger, scope: scope, catalog: catalog, isCategory: category)
                    case .move(let target):
                        BudgetMovementForm(ledger: ledger, scope: scope, catalog: catalog, initialTarget: target)
                    case .cover(let budget):
                        BudgetCoverageForm(ledger: ledger, session: session, scope: scope, catalog: catalog, budget: budget)
                    }
                }
            }
    }

    private func metric(_ title: String, _ amount: Decimal) -> some View {
        LabeledContent(title, value: RubleAmount.label(amount))
    }
}

private struct BudgetDefinitionForm: View {
    private struct Definition: Encodable {
        let id = UUID()
        let name: String
        let parentId: UUID?
    }

    let ledger: OfflineLedger
    let scope: LedgerScope
    let catalog: BudgetCatalog
    let isCategory: Bool
    @State private var name = ""
    @State private var parentID: UUID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Название", text: $name)
                    .accessibilityIdentifier("budget-name")
                if isCategory, !catalog.categories.isEmpty {
                    Picker("Родительская категория", selection: $parentID) {
                        Text("Без родительской категории").tag(nil as UUID?)
                        ForEach(catalog.categories) { category in
                            Text(catalog.categoryPath(for: category)).tag(Optional(category.id))
                        }
                    }
                }
                Button("Создать") {
                    let command = Definition(name: trimmedName, parentId: parentID)
                    let title = isCategory ? "Создание категории" : "Создание бюджета"
                    if ledger.enqueue(command, id: command.id, resource: isCategory ? "categories" : "budgets",
                                      title: title, for: scope) { dismiss() }
                }
                .disabled(trimmedName.isEmpty || trimmedName.utf16.count > 120)
                .accessibilityIdentifier("budget-save")
                if let message = ledger.message { Text(message) }
            }
            .navigationTitle(isCategory ? "Новая категория" : "Новый бюджет")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private struct BudgetMovementForm: View {
    let ledger: OfflineLedger
    let scope: LedgerScope
    let catalog: BudgetCatalog
    let initialTarget: UUID?
    @State private var from: UUID?
    @State private var to: UUID?
    @State private var amount = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                picker("Источник", selection: $from)
                picker("Назначение", selection: $to)
                TextField("Сумма в ₽", text: $amount)
                    .keyboardType(.decimalPad)
                    .accessibilityIdentifier("budget-move-amount")
                Button("Подтвердить перенос") {
                    if let kopecks = RubleAmount.kopecks(amount),
                       submitBudgetMovement(ledger, scope, from: from, to: to, amount: kopecks) { dismiss() }
                }
                .disabled(from == to || RubleAmount.kopecks(amount) == nil)
                .accessibilityIdentifier("budget-move-confirm")
                if let message = ledger.message { Text(message) }
            }
            .navigationTitle("Перенос средств")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        }
        .onAppear {
            to = initialTarget
            #if DEBUG && targetEnvironment(simulator)
            if let value = ProcessInfo.processInfo.environment["FM_UI_BUDGET_AMOUNT"] { amount = value }
            #endif
        }
    }

    private func picker(_ title: String, selection: Binding<UUID?>) -> some View {
        Picker(title, selection: selection) {
            Text("Нераспределённое").tag(nil as UUID?)
            ForEach(catalog.overview.budgets) { budget in
                Text(budget.name).tag(Optional(budget.id))
            }
        }
    }
}

private struct BudgetCoverageForm: View {
    let ledger: OfflineLedger
    let session: MobileSession
    let scope: LedgerScope
    let catalog: BudgetCatalog
    let budget: BudgetSummary
    @State private var coverage: Coverage?
    @State private var error = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let coverage {
                    if coverage.sources.isEmpty {
                        Text("Доступных источников нет.")
                    }
                    ForEach(coverage.sources) { source in
                        let amount = NSDecimalNumber(decimal: min(source.upToKopecks, Decimal(Int64.max))).int64Value
                        Button {
                            if submitBudgetMovement(ledger, scope, from: source.fromBudgetId, to: budget.id, amount: amount) {
                                dismiss()
                            }
                        } label: {
                            LabeledContent("Перенести из «\(catalog.sourceName(source.fromBudgetId))»",
                                           value: RubleAmount.label(Decimal(amount)))
                        }
                        .accessibilityIdentifier("budget-cover-\(catalog.sourceName(source.fromBudgetId))")
                    }
                } else if error {
                    Text("Не удалось проверить источники покрытия. Откройте расчёт повторно при доступной сети.")
                } else {
                    ProgressView("Проверка источников")
                }
                if let message = ledger.message { Text(message) }
            }
            .navigationTitle("Покрыть дефицит")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        }
        .task {
            do {
                let data = try await session.ledgerRequest(scope, resource: "budgets/\(budget.id.uuidString)/coverage")
                coverage = try JSONDecoder().decode(Coverage.self, from: data)
            } catch {
                if !Task.isCancelled { self.error = true }
            }
        }
    }
}

@MainActor
private func submitBudgetMovement(_ ledger: OfflineLedger, _ scope: LedgerScope, from: UUID?, to: UUID?, amount: Int64) -> Bool {
    struct Movement: Encodable {
        let id = UUID()
        let fromBudgetId: UUID?
        let toBudgetId: UUID?
        let amountKopecks: Int64
    }

    let command = Movement(fromBudgetId: from, toBudgetId: to, amountKopecks: amount)
    return ledger.enqueue(command, id: command.id, amount: amount, resource: "budgets/allocations",
                          title: "Перенос средств", for: scope)
}
