import SwiftUI

private struct PercentRow: Identifiable {
    let id: UUID
    var percent: String

    init(_ rule: IncomeRule) {
        id = rule.budgetId
        percent = NSDecimalNumber(decimal: Decimal(rule.basisPoints) / 100).stringValue
    }

    var points: Int? {
        if ["0", "0.0", "0,0", "0.00", "0,00"].contains(percent) { return 0 }
        guard let value = RubleAmount.kopecks(percent), value <= 10000 else { return nil }
        return Int(value)
    }
}

private extension Array where Element == PercentRow {
    var rules: [IncomeRule]? {
        let result = compactMap { row in
            row.points.map { IncomeRule(budgetId: row.id, basisPoints: $0) }
        }
        guard count == result.count, (1...10000).contains(result.reduce(0) { $0 + $1.basisPoints }) else { return nil }
        return result
    }
}

private struct IncomeRulesEditor: View {
    let catalog: BudgetCatalog
    @Binding var rows: [PercentRow]

    var body: some View {
        ForEach($rows) { $row in
            HStack {
                Text(catalog.sourceName(row.id))
                TextField("Доля", text: $row.percent)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                Text("%")
                Button {
                    let id = row.id
                    rows.removeAll { $0.id == id }
                } label: { Image(systemName: "minus.circle") }
                    .accessibilityLabel("Убрать направление")
                    .buttonStyle(.borderless)
            }
        }
        let choices = catalog.overview.budgets.filter { budget in !rows.contains { $0.id == budget.id } }
        if !choices.isEmpty {
            Menu("Добавить направление") {
                ForEach(choices) { budget in
                    Button(budget.name) { rows.append(PercentRow(IncomeRule(budgetId: budget.id, basisPoints: 0))) }
                }
            }
        }
        if rows.rules == nil {
            Text("Укажите доли с точностью до 0,01%. Сумма должна быть больше 0 и не выше 100%.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

private struct EditVersion: Identifiable {
    let id = UUID()
    let kind: String
    var previous: IncomeVersion?
    var overrides: [IncomeRule]?
}

struct IncomeSettings: View {
    let ledger: OfflineLedger
    let scope: LedgerScope
    let session: MobileSession
    let catalog: BudgetCatalog
    @State private var edit: EditVersion?

    var body: some View {
        FinanceCard {
            DisclosureGroup("Сценарии доходов") {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(ledger.incomeVersions) { item in
                        Button {
                            edit = EditVersion(kind: item.kind, previous: item)
                        } label: {
                            Label(item.name, systemImage: item.kind == "template" ? "percent" : "banknote")
                        }
                    }
                    Button("Новый сценарий") { edit = EditVersion(kind: "template") }
                    Button("Новый источник") { edit = EditVersion(kind: "source") }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 12)
            }
        }
        .sheet(item: $edit) { item in
            VersionForm(edit: item, catalog: catalog, ledger: ledger, session: session, scope: scope)
        }
    }
}

private struct VersionForm: View {
    let edit: EditVersion
    let catalog: BudgetCatalog
    let ledger: OfflineLedger
    let session: MobileSession
    let scope: LedgerScope
    var didSave: ((IncomeVersion) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [PercentRow] = []
    @State private var name = ""
    @State private var defaultID: UUID?
    @State private var saving = false
    @State private var message: String?

    private var isTemplate: Bool { edit.kind == "template" }
    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Название", text: $name)
                if isTemplate {
                    if catalog.overview.budgets.isEmpty { Text("Сначала создайте бюджет.") }
                    IncomeRulesEditor(catalog: catalog, rows: $rows)
                } else {
                    Picker("По умолчанию", selection: $defaultID) {
                        Text("Без распределения").tag(nil as UUID?)
                        ForEach(ledger.incomeVersions.filter { $0.kind == "template" }) { template in
                            Text(template.name).tag(Optional(template.itemId))
                        }
                    }
                }
                if let message { Text(message).foregroundStyle(.red) }
                Button(edit.previous == nil ? "Создать" : "Сохранить новую версию") {
                    saving = true
                    Task { await save() }
                }
                .disabled(title.isEmpty || title.utf16.count > 120 || (isTemplate && rows.rules == nil))
            }
            .disabled(saving)
            .navigationTitle(isTemplate ? "Сценарий" : "Источник дохода")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        }
        .interactiveDismissDisabled(saving)
        .onAppear {
            name = edit.previous?.name ?? ""
            defaultID = edit.previous?.defaultTemplateId
            rows = (edit.overrides ?? edit.previous?.rules ?? []).map(PercentRow.init)
        }
    }

    private func save() async {
        defer { saving = false }
        let version = IncomeVersion(id: edit.id, itemId: edit.previous?.itemId ?? edit.id,
                                    version: (edit.previous?.version ?? 0) + 1, kind: edit.kind, name: title,
                                    defaultTemplateId: defaultID, rules: isTemplate ? rows.rules : nil)
        do {
            let body = try JSONEncoder().encode(version)
            _ = try await session.ledgerRequest(scope, resource: "income/versions", body: body)
            try await ledger.refreshIncome(scope, session: session)
            didSave?(version)
            dismiss()
        } catch SessionError.rejected(409) {
            try? await ledger.refreshIncome(scope, session: session)
            message = "Версия изменилась. Откройте настройки заново и проверьте изменения."
        } catch {
            message = "Сервер не подтвердил сохранение. Проверьте соединение и повторите."
        }
    }
}

struct IncomeForm: View {
    let ledger: OfflineLedger
    let session: MobileSession
    let scope: LedgerScope
    var retry: LedgerCommand?
    let saved: () -> Void
    @State private var amount = ""
    @State private var accountID: UUID?
    @State private var bookedOn = Date()
    @State private var sourceID: UUID?
    @State private var template: IncomeVersion?
    @State private var rows: [PercentRow] = []
    @State private var cover = false
    @State private var edit: EditVersion?
    @State private var offline = false
    @State private var submitted = false
    @State private var reviewing = false

    private var plan: IncomePlan? {
        guard let catalog = ledger.budgetCatalog, let value = RubleAmount.kopecks(amount) else { return nil }
        guard template == nil || rows.rules != nil else { return nil }
        let selection = IncomeSelection(sourceId: sourceID, templateId: template?.itemId, version: template?.version,
                                       rules: template == nil ? [] : rows.rules ?? [], coverFirst: template != nil && cover)
        return IncomePlan.calculate(value, selection: selection, overview: catalog.overview)
    }

    var body: some View {
        Form {
            Section {
                TextField("Сумма в ₽", text: $amount)
                    .keyboardType(.decimalPad)
                    .accessibilityIdentifier("ledger-amount")
                Picker("На счёт", selection: $accountID) {
                    Text("Выберите счёт").tag(nil as UUID?)
                    ForEach(ledger.accounts) { account in Text(account.name).tag(Optional(account.id)) }
                }
                DatePicker("Дата", selection: $bookedOn, displayedComponents: .date)
                if ledger.accounts.isEmpty { Text("Для записи дохода загрузите счета при подключении к сети.") }
            }
            if let catalog = ledger.budgetCatalog {
                options(catalog)
                if let plan, let value = RubleAmount.kopecks(amount), template != nil {
                    preview(plan, amount: value, catalog: catalog)
                }
            }
            Section {
                if offline { Text("Расчёт по сохранённым данным. Сервер проверит его при синхронизации.").font(.footnote) }
                if let message = ledger.message { Text(message) }
                Button(template == nil ? "Сохранить доход" : "Подтвердить распределение", action: save)
                    .disabled(!canSave)
                    .accessibilityIdentifier("ledger-save")
                Button("Закрыть без сохранения", role: .cancel, action: saved)
                    .accessibilityIdentifier("income-cancel")
            }
        }
        .onChange(of: ledger.accounts.map(\.id), initial: true) { _, ids in
            if ids.count == 1, accountID == nil { accountID = ids.first }
        }
        .task {
            if let retry {
                reviewing = true
                amount = NSDecimalNumber(decimal: Decimal(retry.amountKopecks) / 100).stringValue
                accountID = retry.toAccountId
                bookedOn = Self.dateFormat.date(from: retry.bookedOn) ?? Date()
            }
            #if DEBUG && targetEnvironment(simulator)
            if let value = ProcessInfo.processInfo.environment["FM_UI_LEDGER_AMOUNT"] { amount = value }
            #endif
            do {
                try await ledger.refreshBudgetCatalog(scope, session: session)
                try await ledger.refreshIncome(scope, session: session)
            } catch { offline = true }
            if let previous = retry?.incomePlan {
                sourceID = previous.selection.sourceId
                select(previous.selection.templateId)
                if template?.version == previous.selection.version {
                    rows = previous.selection.rules.map(PercentRow.init)
                }
                cover = previous.selection.coverFirst
            }
            reviewing = false
        }
        .sheet(item: $edit) { item in
            if let catalog = ledger.budgetCatalog {
                VersionForm(edit: item, catalog: catalog, ledger: ledger, session: session, scope: scope) { version in
                    if version.kind == "template" { select(version.itemId) }
                    else { sourceID = version.itemId; select(version.defaultTemplateId) }
                }
            }
        }
    }

    @ViewBuilder
    private func options(_ catalog: BudgetCatalog) -> some View {
        Section("Распределение") {
            if let previous = retry?.incomePlan {
                Text("Сервер отклонил предыдущий расчёт. Проверьте суммы перед повторным подтверждением.")
                ForEach(previous.shares) { line in
                    LabeledContent("Было · \(catalog.sourceName(line.id))", value: RubleAmount.label(Decimal(line.amountKopecks)))
                }
            }
            if ledger.incomeVersions.contains(where: { $0.kind == "source" }) {
                Picker("Источник", selection: Binding(get: { sourceID }, set: { id in
                    sourceID = id
                    select(ledger.incomeVersions.first { $0.kind == "source" && $0.itemId == id }?.defaultTemplateId)
                })) {
                    Text("Не указан").tag(nil as UUID?)
                    ForEach(ledger.incomeVersions.filter { $0.kind == "source" }) { item in
                        Text(item.name).tag(Optional(item.itemId))
                    }
                }
                .accessibilityIdentifier("income-source")
            }
            Picker("Сценарий", selection: Binding(get: { template?.itemId }, set: select)) {
                Text("Без распределения").tag(nil as UUID?)
                ForEach(ledger.incomeVersions.filter { $0.kind == "template" }) { item in
                    Text(item.name).tag(Optional(item.itemId))
                }
            }
            .accessibilityIdentifier("income-template")
            Menu("Создать") {
                Button("Источник дохода") { edit = EditVersion(kind: "source") }
                Button("Сценарий") { edit = EditVersion(kind: "template") }
            }
            if let template {
                DisclosureGroup("Изменить доли для этого дохода") {
                    IncomeRulesEditor(catalog: catalog, rows: $rows)
                    Button("Обновить шаблон…") {
                        edit = EditVersion(kind: "template", previous: template, overrides: rows.rules)
                    }
                    .disabled(rows.rules == nil)
                }
            }
        }
    }

    @ViewBuilder
    private func preview(_ plan: IncomePlan, amount: Int64, catalog: BudgetCatalog) -> some View {
        Section("Предпросмотр") {
            LabeledContent("Поступление", value: RubleAmount.label(Decimal(amount)))
            if plan.gapKopecks > 0 {
                LabeledContent("Дефицит обеспечения", value: RubleAmount.label(plan.gapKopecks))
                Toggle("Сначала покрыть дефицит", isOn: $cover)
                if cover {
                    LabeledContent("На покрытие", value: RubleAmount.label(Decimal(plan.heldKopecks)))
                    ForEach(plan.coverage) { line in
                        LabeledContent(catalog.sourceName(line.id), value: RubleAmount.label(Decimal(line.amountKopecks)))
                    }
                    LabeledContent("База расчёта", value: RubleAmount.label(Decimal(amount - plan.heldKopecks)))
                }
            }
            ForEach(plan.shares) { line in
                HStack {
                    Text(catalog.sourceName(line.id))
                    Spacer()
                    Text(RubleAmount.label(Decimal(line.amountKopecks)))
                        .accessibilityIdentifier("income-share-\(catalog.sourceName(line.id))")
                }
            }
            LabeledContent("Остаток после распределения", value: RubleAmount.label(Decimal(plan.freeRemainder)))
            if plan.exceedsFunds(amount: amount, overview: catalog.overview) {
                Text("Для резервов недостаточно денег. Измените доли, выберите покрытие или сохраните без распределения.")
                    .foregroundStyle(.red)
            }
        }
    }

    private func select(_ id: UUID?) {
        template = ledger.incomeVersions.first { $0.kind == "template" && $0.itemId == id }
        rows = (template?.rules ?? []).map(PercentRow.init)
        cover = false
    }

    private var canSave: Bool {
        guard !submitted, !reviewing, accountID != nil, let value = RubleAmount.kopecks(amount) else { return false }
        if template == nil { return true }
        guard let plan, let catalog = ledger.budgetCatalog else { return false }
        return !plan.exceedsFunds(amount: value, overview: catalog.overview)
    }

    static var dateFormat: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    private func save() {
        guard canSave, let value = RubleAmount.kopecks(amount) else { return }
        let command = LedgerCommand(id: retry?.id ?? UUID(), kind: "income", bookedOn: Self.dateFormat.string(from: bookedOn),
                                    amountKopecks: value, fromAccountId: nil, toAccountId: accountID,
                                    budgetId: nil, categoryId: nil, incomePlan: sourceID == nil && template == nil ? nil : plan)
        if ledger.enqueue(command, title: "Доход", for: scope) {
            submitted = true
            saved()
        }
    }
}
