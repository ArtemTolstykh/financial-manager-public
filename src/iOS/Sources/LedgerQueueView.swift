import SwiftUI

struct LedgerQueueView: View {
    let ledger: OfflineLedger
    let session: MobileSession
    let scope: LedgerScope
    let openOperation: (JournalOperation) -> Void
    @State private var reviewed: QueuedLedgerOperation?

    var body: some View {
        let operations = ledger.operations.filter { !$0.isBudgetCommand }
        if !operations.isEmpty || ledger.message != nil {
            FinanceCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Операции с этого устройства").font(.headline)
                    ForEach(operations, id: \.commandID) { operation in
                        let status = DeliveryStatus(rawValue: operation.delivery) ?? .conflict
                        HStack {
                            VStack(alignment: .leading) {
                                Text(operation.title)
                                Text((Decimal(operation.amountKopecks) / 100).formatted(.currency(code: "RUB")))
                            }
                            Spacer()
                            Text(status.title).font(.subheadline)
                                .accessibilityIdentifier("ledger-status-\(status.rawValue)")
                        }
                        if let income = operation.income, income.incomePlan != nil, status != .local {
                            Button(status == .conflict ? "Проверить распределение" : "Распределение дохода") {
                                reviewed = operation
                            }
                        } else if let entry = operation.journalOperation, status != .conflict,
                                  entry.kind == "expense" || entry.kind == "income" {
                            Button("Открыть операцию") { openOperation(entry) }
                                .accessibilityIdentifier("open-queued-\(entry.kind)")
                        }
                    }
                    if ledger.syncDelayed {
                        Text("Синхронизация прервана. Повторим автоматически.")
                            .font(.subheadline)
                            .accessibilityIdentifier("ledger-sync-delayed")
                    }
                    if let message = ledger.message { Text(message).font(.subheadline) }
                }
            }
            .sheet(item: $reviewed) { item in
                NavigationStack {
                    if let command = item.income {
                        if item.delivery == DeliveryStatus.conflict.rawValue {
                            IncomeForm(ledger: ledger, session: session, scope: scope, retry: command) { reviewed = nil }
                        } else {
                            IncomeDetails(command: command, ledger: ledger, session: session, scope: scope)
                        }
                    }
                }
            }
        }
    }
}

struct LedgerOperationForm: View {
    let action: AddAction
    let ledger: OfflineLedger
    let scope: LedgerScope
    let session: MobileSession?
    let saved: () -> Void
    @State private var amount = ""
    @State private var bookedOn = Date()
    @State private var fromAccount: UUID?
    @State private var toAccount: UUID?
    @State private var budgetID: UUID?
    @State private var categoryID: UUID?
    @State private var showsFirstAccount = false
    @State private var offeredFirstAccount = false

    private var needsFirstAccount: Bool {
        action == .expense && session != nil && ledger.hasLoadedAccounts && ledger.accounts.isEmpty
    }

    var body: some View {
        Form {
            if ledger.accounts.isEmpty {
                if needsFirstAccount {
                    Button("Создать счёт") { showsFirstAccount = true }
                        .accessibilityIdentifier("expense-create-first-account")
                } else if ledger.hasLoadedAccounts {
                    Text("Список счетов пуст. Создайте счёт на главной.")
                } else if ledger.syncDelayed {
                    Text("Подключитесь к сети, чтобы загрузить счета.")
                } else {
                    ProgressView("Загружаем счета")
                }
            } else {
                if action != .income { accountPicker("Со счёта", selection: $fromAccount) }
                if action != .expense { accountPicker("На счёт", selection: $toAccount) }
                TextField("Сумма в ₽", text: $amount)
                    .keyboardType(.decimalPad)
                    .accessibilityIdentifier("ledger-amount")
                DatePicker("Дата", selection: $bookedOn, displayedComponents: .date)
                if action == .expense, let catalog = ledger.budgetCatalog {
                    if !catalog.overview.budgets.isEmpty {
                        Picker("Бюджет", selection: $budgetID) {
                            Text("Без бюджета").tag(nil as UUID?)
                            ForEach(catalog.overview.budgets) { budget in
                                Text(budget.name).tag(Optional(budget.id))
                            }
                        }
                        .accessibilityIdentifier("ledger-budget-picker")
                    }
                    if !catalog.categories.isEmpty {
                        Picker("Категория", selection: $categoryID) {
                            Text("Без категории").tag(nil as UUID?)
                            ForEach(catalog.categories) { category in
                                Text(catalog.categoryPath(for: category)).tag(Optional(category.id))
                            }
                        }
                        .accessibilityIdentifier("ledger-category-picker")
                    }
                }
                Button("Сохранить", action: save)
                    .disabled(amountKopecks == nil || !accountsSelected)
                    .accessibilityIdentifier("ledger-save")
            }
            if let message = ledger.message { Text(message) }
        }
        .sheet(isPresented: $showsFirstAccount) {
            if let session {
                FirstAccountForm(session: session, scope: scope, saved: { account in
                    ledger.recordCreatedAccount(account, for: scope)
                    fromAccount = account.id
                    bookedOn = Date()
                    showsFirstAccount = false
                }, cancel: { showsFirstAccount = false })
            }
        }
        .onChange(of: needsFirstAccount, initial: true) { _, needed in
            if needed && !offeredFirstAccount {
                offeredFirstAccount = true
                showsFirstAccount = true
            }
        }
        .task {
            if action == .expense, let session {
                try? await ledger.refreshBudgetCatalog(scope, session: session)
            }
        }
        .onChange(of: ledger.accounts.map(\.id), initial: true) { _, ids in
            if ids.count == 1, action != .transfer {
                if action == .income { toAccount = ids.first }
                else { fromAccount = ids.first }
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        .onAppear {
            if let value = ProcessInfo.processInfo.environment["FM_UI_LEDGER_AMOUNT"] { amount = value }
        }
        #endif
    }

    private func accountPicker(_ title: String, selection: Binding<UUID?>) -> some View {
        Picker(title, selection: selection) {
            Text("Выберите счёт").tag(nil as UUID?)
            ForEach(ledger.accounts) { account in
                Text(account.name).tag(Optional(account.id))
            }
        }
        .accessibilityIdentifier(title == "Со счёта" ? "ledger-from-account" : "ledger-to-account")
    }

    private var accountsSelected: Bool {
        switch action {
        case .income: toAccount != nil
        case .expense: fromAccount != nil
        case .transfer: fromAccount != nil && toAccount != nil && fromAccount != toAccount
        case .receipt: false
        }
    }

    private var amountKopecks: Int64? { RubleAmount.kopecks(amount) }

    private func save() {
        guard accountsSelected, let amountKopecks else { return }
        let command = LedgerCommand(id: UUID(), kind: action.rawValue, bookedOn: IncomeForm.dateFormat.string(from: bookedOn),
                                    amountKopecks: amountKopecks, fromAccountId: fromAccount, toAccountId: toAccount,
                                    budgetId: budgetID, categoryId: categoryID)
        if ledger.enqueue(command, title: action.title, for: scope) { saved() }
    }
}

enum RubleAmount {
    static func label(_ kopecks: Decimal) -> String {
        (kopecks / 100).formatted(.currency(code: "RUB"))
    }

    static func kopecks(_ amount: String, allowsZero: Bool = false) -> Int64? {
        let parts = amount.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".").split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
        }), let rubles = Int64(parts[0]), rubles <= Int64.max / 100 else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard fraction.count <= 2 else { return nil }
        let kopecks = (Int64(fraction) ?? 0) * (fraction.count == 1 ? 10 : 1)
        let result = (rubles * 100).addingReportingOverflow(kopecks)
        return !result.overflow && (allowsZero || result.partialValue > 0) ? result.partialValue : nil
    }

}
