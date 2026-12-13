import SwiftUI

struct FamilyMemberRow: Decodable, Identifiable {
    let id: UUID
    let login: String
    let role: String
    let isCurrent: Bool

    var title: String {
        switch role {
        case "owner": "Владелец"
        case "admin": "Администратор"
        case "observer": "Наблюдатель"
        default: "Участник"
        }
    }
}

struct FamilySummary: Decodable {
    struct Member: Decodable, Identifiable {
        let id: UUID
        let login: String
        let fixedKopecks: Int64?
        let basisPoints: Int?
        let contributedKopecks: Decimal
        let progressPercent: Decimal?
        let heldKopecks: Decimal
    }

    struct Statistics: Decodable {
        let from: String
        let until: String
        let openingKopecks: Decimal
        let closingKopecks: Decimal
        let incomeKopecks: Decimal
        let expenseKopecks: Decimal
        let contributionsKopecks: Decimal
        let distributedKopecks: Decimal
        let adjustmentsKopecks: Decimal
        let compensationNetKopecks: Decimal?
    }

    let month: String
    let version: Int
    let goalKopecks: Int64?
    let contributedKopecks: Decimal
    let progressPercent: Decimal?
    let ownGoalKopecks: Decimal?
    let members: [Member]
    let statistics: Statistics
    let closed: Bool
}

struct FamilyAccount: Decodable, Identifiable {
    let id: UUID
    let name: String
    let balanceKopecks: Decimal
}

struct FamilyAccounts: Decodable {
    let accounts: [FamilyAccount]
}

struct FamilyJournal: Decodable {
    struct Operation: Decodable, Identifiable {
        struct Posting: Decodable {
            let accountId: UUID?
            let amountKopecks: Decimal
        }

        let id: UUID
        let kind: String
        let bookedOn: String
        let amountKopecks: Decimal
        let actorId: UUID
        let reversesId: UUID?
        let postings: [Posting]
        let familyMovement: String?

        var title: String {
            if kind == "reversal" { return "Отмена" }
            return switch familyMovement ?? kind {
            case "opening": "Начальный остаток"
            case "income": "Доход"
            case "expense", "spend": "Расход"
            case "transfer": "Перевод"
            case "contribution": "Взнос"
            case "compensation": "Компенсация"
            case "shared_purchase": "Оплата чека"
            case "purchase_refund": "Возврат покупки"
            case "release": "Снятие резерва"
            case "payout": "Распределение остатка"
            case "adjustment": "Сверка"
            default: "Движение средств"
            }
        }
    }

    let operations: [Operation]
    let nextCursor: String?
}

private struct FamilySnapshot {
    let summary: FamilySummary
    let accounts: FamilyAccounts
    let members: [FamilyMemberRow]
    let journal: FamilyJournal
    let budgets: BudgetOverviewResponse
}

enum FamilyFormat {
    static var today: String { date(Date()) }

    static func date(_ date: Date) -> String {
        let formatter = IncomeForm.dateFormat
        formatter.timeZone = TimeZone(identifier: "Europe/Moscow")
        return formatter.string(from: date)
    }

    static func month(_ date: Date) -> String { String(Self.date(date).prefix(7)) + "-01" }
    static func percent(_ value: Decimal) -> String {
        value.formatted(.number.precision(.fractionLength(0...2))) + "%"
    }

    static func error(_ error: Error) -> String {
        switch error {
        case SessionError.rejected(400): "Проверьте поля и выбранные суммы."
        case SessionError.rejected(404): "Доступ, счёт или приглашение недоступны."
        case SessionError.rejected(409): "Данные изменились или не выполнены условия. Обновите экран и проверьте суммы и согласия."
        default: "Не удалось связаться с сервером. Проверьте подключение и повторите."
        }
    }
}

extension MobileSession {
    func familyRead<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        let data = try await authorizedRequest(path: "/api/v1/" + path, query: query)
        return try JSONDecoder().decode(T.self, from: data)
    }

    @discardableResult
    func familyPost(_ path: String, _ body: some Encodable) async throws -> Data {
        try await authorizedRequest(path: "/api/v1/" + path, body: JSONEncoder().encode(body))
    }
}

struct FamilyView: View {
    let session: MobileSession
    let personal: LedgerScope
    @State private var spaces: [MobileSpace] = []
    @State private var selected: UUID?
    @State private var snapshot: FamilySnapshot?
    @State private var screen: Screen?
    @State private var message: String?
    @State private var period = "month"
    @State private var date = Date()
    @State private var older: [FamilyJournal.Operation] = []
    @State private var nextCursor: String?
    @State private var loadingMore = false
    @State private var refreshGeneration = 0

    private enum Screen: String, Identifiable {
        case create, accept, members, movement, plan, close, budget, purchases
        var id: String { rawValue }
    }

    private var space: MobileSpace? { spaces.first { $0.id == selected } }
    private var manages: Bool { space?.role == "owner" || space?.role == "admin" }
    private var canWrite: Bool { space?.role != nil && space?.role != "observer" }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            FinanceCard {
                if !spaces.isEmpty {
                    Picker("Семейный счёт", selection: $selected) {
                        ForEach(spaces) { item in
                            Text(item.name ?? "Семейный счёт").tag(Optional(item.id))
                        }
                    }
                    .accessibilityIdentifier("family-account-picker")
                }
                Button("Создать семейный счёт") { screen = .create }
                    .accessibilityIdentifier("create-family")
                Button("Принять приглашение") { screen = .accept }
                Button("Обновить") { refreshGeneration += 1 }
                if let message { Text(message).font(.footnote) }
            }
            if let snapshot, let space {
                overview(snapshot, space: space)
                plan(snapshot.summary)
                statistics(snapshot.summary.statistics)
                if !snapshot.budgets.budgets.isEmpty || manages {
                    FinanceCard {
                        Text("Общие бюджеты").font(.headline)
                        ForEach(snapshot.budgets.budgets) { budget in
                            LabeledContent(budget.name, value: RubleAmount.label(budget.balanceKopecks))
                        }
                        if manages { Button("Настроить бюджеты") { screen = .budget } }
                    }
                }
                journal(snapshot)
            }
        }
        .task(id: refreshGeneration) { await loadSpaces() }
        .task(id: reloadKey) {
            guard let selected else { return }
            while !Task.isCancelled {
                await loadSpaces()
                guard self.selected == selected else { return }
                await load(selected)
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
        .onChange(of: selected) { _, _ in
            snapshot = nil
            older = []
            nextCursor = nil
        }
        .sheet(item: $screen) { action in
            NavigationStack {
                switch action {
                case .create, .accept:
                    FamilyEnrollment(session: session, create: action == .create) { id in
                        screen = nil
                        selected = id
                        refreshGeneration += 1
                    }
                default:
                    if let space, let snapshot {
                        let done = { screen = nil; refreshGeneration += 1 }
                        switch action {
                        case .members:
                            FamilyMembersForm(session: session, space: space, members: snapshot.members, done: done)
                        case .movement:
                            FamilyMovementForm(session: session, personal: personal, space: space, accounts: snapshot.accounts.accounts,
                                               operations: snapshot.journal.operations, budgets: snapshot.budgets.budgets, done: done)
                        case .plan:
                            FamilyPlanForm(session: session, space: space, members: snapshot.members, summary: snapshot.summary, done: done)
                        case .close:
                            FamilyClosureForm(session: session, personal: personal, space: space, members: snapshot.members, done: done)
                        case .budget:
                            FamilyBudgetForm(session: session, space: space, overview: snapshot.budgets, done: done)
                        case .purchases:
                            SharedPurchasesView(session: session, personal: personal, space: space, members: snapshot.members,
                                accounts: snapshot.accounts.accounts, budgets: snapshot.budgets.budgets)
                        default: EmptyView()
                        }
                    }
                }
            }
        }
    }

    private var reloadKey: String {
        "\(selected?.uuidString ?? "")/\(period)/\(FamilyFormat.date(date))/\(refreshGeneration)"
    }

    private func overview(_ snapshot: FamilySnapshot, space: MobileSpace) -> some View {
        FinanceCard {
            let balance = snapshot.accounts.accounts.reduce(Decimal.zero) { $0 + $1.balanceKopecks }
            HStack {
                Text(space.mode == "virtual" ? "Семейный резерв" : "Общий баланс")
                Spacer()
                Text(RubleAmount.label(balance)).accessibilityIdentifier("family-balance")
            }
            if space.mode == "virtual" {
                ForEach(snapshot.summary.members.filter { $0.heldKopecks > 0 }) { member in
                    LabeledContent("У \(member.login)", value: RubleAmount.label(member.heldKopecks))
                }
            }
            if canWrite {
                Button("Записать движение") { screen = .movement }
                    .accessibilityIdentifier("family-movement")
            }
            Button("Участники и доступ") { screen = .members }
                .accessibilityIdentifier("family-members")
            Button("Покупки и компенсации") { screen = .purchases }
                .accessibilityIdentifier("family-purchases")
        }
    }

    private func plan(_ summary: FamilySummary) -> some View {
        FinanceCard {
            Text("План взносов за \(summary.month.prefix(7))").font(.headline)
            if let goal = summary.goalKopecks {
                LabeledContent("Общая цель", value: RubleAmount.label(Decimal(goal)))
            }
            LabeledContent("Внесено", value: RubleAmount.label(summary.contributedKopecks))
            if let progress = summary.progressPercent {
                LabeledContent("Выполнение плана", value: FamilyFormat.percent(progress))
            }
            ForEach(summary.members) { member in
                LabeledContent(member.login) {
                    Text(RubleAmount.label(member.contributedKopecks))
                    if let progress = member.progressPercent {
                        Text(FamilyFormat.percent(progress)).font(.caption)
                    }
                }
            }
            if let target = summary.ownGoalKopecks {
                LabeledContent("Мой расчёт по доходу", value: RubleAmount.label(target))
            }
            if manages && !summary.closed { Button("Настроить план") { screen = .plan } }
            if canWrite { Button("Закрытие месяца") { screen = .close } }
        }
    }

    private func statistics(_ stats: FamilySummary.Statistics) -> some View {
        FinanceCard {
            Text("Статистика").font(.headline)
            Picker("Период", selection: $period) {
                Text("Неделя").tag("week")
                Text("Месяц").tag("month")
                Text("Квартал").tag("quarter")
                Text("Год").tag("year")
            }
            .pickerStyle(.segmented)
            DatePicker("Дата периода", selection: $date, displayedComponents: .date)
            LabeledContent("Остаток на начало", value: RubleAmount.label(stats.openingKopecks))
            LabeledContent("Взносы", value: RubleAmount.label(stats.contributionsKopecks))
            LabeledContent("Доходы", value: RubleAmount.label(stats.incomeKopecks))
            LabeledContent("Расходы", value: RubleAmount.label(stats.expenseKopecks))
            LabeledContent("Возвращено участникам", value: RubleAmount.label(stats.distributedKopecks))
            if let compensation = stats.compensationNetKopecks, compensation != 0 {
                LabeledContent("Сальдо компенсаций", value: RubleAmount.label(compensation))
            }
            LabeledContent("Начальные остатки и сверки", value: RubleAmount.label(stats.adjustmentsKopecks))
            LabeledContent("Остаток на конец", value: RubleAmount.label(stats.closingKopecks))
        }
    }

    private func journal(_ snapshot: FamilySnapshot) -> some View {
        FinanceCard {
            Text("Общий журнал").font(.headline)
            ForEach(snapshot.journal.operations + older) { operation in
                LabeledContent(operation.title) {
                    Text(RubleAmount.label(operation.amountKopecks))
                    let name = snapshot.members.first { $0.id == operation.actorId }?.login
                        ?? snapshot.summary.members.first { $0.id == operation.actorId }?.login
                    Text([operation.bookedOn, name].compactMap { $0 }.joined(separator: " · ")).font(.caption)
                }
            }
            if nextCursor != nil {
                Button("Показать ещё") { Task { await loadOlder() } }
                    .disabled(loadingMore)
            }
        }
    }

    private func loadSpaces() async {
        do {
            let all: [MobileSpace] = try await session.familyRead("spaces")
            try Task.checkCancellation()
            spaces = all.filter { $0.kind == "family" }
            if !spaces.contains(where: { $0.id == selected }) { selected = spaces.first?.id }
        } catch is CancellationError {
        } catch {
            snapshot = nil
            message = FamilyFormat.error(error)
        }
    }

    private func load(_ id: UUID) async {
        let ledger = "spaces/\(id.uuidString)"
        let family = "families/\(id.uuidString)"
        do {
            let query = [URLQueryItem(name: "date", value: FamilyFormat.date(date)), URLQueryItem(name: "period", value: period)]
            let summary: FamilySummary = try await session.familyRead(family + "/summary", query: query)
            let accounts: FamilyAccounts = try await session.familyRead(ledger + "/accounts")
            let members: [FamilyMemberRow] = try await session.familyRead(family + "/members")
            let journal: FamilyJournal = try await session.familyRead(ledger + "/operations")
            let budgets: BudgetOverviewResponse = try await session.familyRead(ledger + "/budgets")
            try Task.checkCancellation()
            guard selected == id else { return }
            if older.isEmpty || snapshot?.journal.nextCursor != journal.nextCursor {
                older = []
                nextCursor = journal.nextCursor
            }
            snapshot = FamilySnapshot(summary: summary, accounts: accounts, members: members, journal: journal, budgets: budgets)
            message = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, selected == id else { return }
            snapshot = nil
            older = []
            nextCursor = nil
            screen = nil
            message = FamilyFormat.error(error)
            if case SessionError.rejected(404) = error { await loadSpaces() }
        }
    }

    private func loadOlder() async {
        guard let id = selected, let cursor = nextCursor else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let page: FamilyJournal = try await session.familyRead("spaces/\(id.uuidString)/operations",
                query: [URLQueryItem(name: "cursor", value: cursor)])
            guard selected == id, snapshot != nil else { return }
            older.append(contentsOf: page.operations)
            nextCursor = page.nextCursor
        } catch {
            message = FamilyFormat.error(error)
        }
    }
}
