import SwiftUI

struct FamilySubmit: View {
    let title: String
    var enabled = true
    var role: ButtonRole?
    let action: () async throws -> Void
    @State private var sending = false
    @State private var message: String?

    var body: some View {
        Button(title, role: role) {
            sending = true
            message = nil
            Task {
                defer { sending = false }
                do { try await action() }
                catch { message = FamilyFormat.error(error) }
            }
        }
        .disabled(!enabled || sending)
        if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
    }
}

struct FamilyEnrollment: View {
    let session: MobileSession
    let create: Bool
    let done: (UUID) -> Void
    @State private var id = UUID()
    @State private var value = ""
    @State private var mode = "bank"

    private struct Result: Decodable { let id: UUID }
    private struct NewFamily: Encodable { let id: UUID; let name: String; let mode: String }

    var body: some View {
        Form {
            TextField(create ? "Название" : "Код приглашения", text: $value)
                .textInputAutocapitalization(create ? .sentences : .never)
                .autocorrectionDisabled(!create)
                .accessibilityIdentifier("family-enrollment-value")
            if create {
                Picker("Где хранятся деньги", selection: $mode) {
                    Text("Общий банковский счёт").tag("bank")
                    Text("На личных счетах").tag("virtual")
                }
            }
            FamilySubmit(title: create ? "Создать счёт" : "Присоединиться",
                         enabled: !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let data = if create {
                    try await session.familyPost("families", NewFamily(id: id, name: clean, mode: mode))
                } else {
                    try await session.familyPost("families/accept", ["code": clean])
                }
                done(try JSONDecoder().decode(Result.self, from: data).id)
            }
        }
        .navigationTitle(create ? "Семейный счёт" : "Приглашение")
    }
}

struct FamilyMembersForm: View {
    let session: MobileSession
    let space: MobileSpace
    let members: [FamilyMemberRow]
    let done: () -> Void
    @State private var login = ""
    @State private var role = "member"
    @State private var createdCode: String?
    @State private var invited: [Invitation] = []
    @State private var message: String?

    private struct Invitation: Decodable, Identifiable {
        let id: UUID
        let login: String
    }
    private struct Issued: Decodable { let code: String }
    private struct Change: Encodable { let userId: UUID }
    private var path: String { "families/\(space.id.uuidString)" }
    private var manages: Bool { ["owner", "admin"].contains(space.role ?? "") }

    var body: some View {
        Form {
            Section("Участники") {
                ForEach(members) { member in
                    LabeledContent(member.login, value: member.title)
                    if manages, !member.isCurrent, member.role != "owner", member.role != "admin" || space.role == "owner" {
                        FamilySubmit(title: "Отозвать доступ · \(member.login)", role: .destructive) {
                            try await session.familyPost(path + "/members/revoke", Change(userId: member.id))
                            done()
                        }
                    }
                    if space.role == "owner" && ["admin", "member"].contains(member.role) {
                        FamilySubmit(title: "Передать владение · \(member.login)", role: .destructive) {
                            try await session.familyPost(path + "/transfer-owner", Change(userId: member.id))
                            done()
                        }
                    }
                    if !member.isCurrent && space.role != "observer" && ["member", "admin"].contains(member.role) {
                        FamilySubmit(title: "Согласиться на исключение · \(member.login)") {
                            try await session.familyPost(path + "/members/approve-revocation", Change(userId: member.id))
                            done()
                        }
                    }
                }
            }
            if manages {
                Section("Приглашения") {
                    TextField("Логин получателя", text: $login)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Picker("Роль", selection: $role) {
                        Text("Участник").tag("member")
                        Text("Наблюдатель").tag("observer")
                        if space.role == "owner" { Text("Администратор").tag("admin") }
                    }
                    FamilySubmit(title: "Выпустить код на 24 часа", enabled: !login.isEmpty) {
                        let data = try await session.familyPost(path + "/invitations",
                            ["id": UUID().uuidString, "login": login, "role": role])
                        createdCode = try JSONDecoder().decode(Issued.self, from: data).code
                        try await refresh()
                    }
                    if let createdCode {
                        Text(createdCode).textSelection(.enabled)
                        ShareLink(item: createdCode) { Label("Поделиться кодом", systemImage: "square.and.arrow.up") }
                    }
                    ForEach(invited) { invite in
                        FamilySubmit(title: "Отозвать код · \(invite.login)", role: .destructive) {
                            try await session.familyPost(path + "/invitations/\(invite.id.uuidString)/revoke", [String: String]())
                            createdCode = nil
                            try await refresh()
                        }
                    }
                }
            }
            if space.role != "owner" {
                FamilySubmit(title: "Выйти из семейного пространства", role: .destructive) {
                    try await session.familyPost(path + "/leave", [String: String]())
                    done()
                }
            }
            if let message { Text(message) }
        }
        .navigationTitle("Участники и доступ")
        .task {
            guard manages else { return }
            do { try await refresh() } catch { message = FamilyFormat.error(error) }
        }
    }

    private func refresh() async throws {
        invited = try await session.familyRead(path + "/invitations")
    }
}

struct FamilyMovementForm: View {
    let session: MobileSession
    let personal: LedgerScope
    let space: MobileSpace
    let accounts: [FamilyAccount]
    let operations: [FamilyJournal.Operation]
    let budgets: [BudgetSummary]
    let done: () -> Void
    @State private var id = UUID()
    @State private var kind = "contribution"
    @State private var personalAccounts: [FamilyAccount] = []
    @State private var account: UUID?
    @State private var destination: UUID?
    @State private var budget: UUID?
    @State private var reversal: UUID?
    @State private var amount = ""
    @State private var reason = ""
    @State private var date = Date()
    @State private var message: String?

    private struct Movement: Encodable {
        let id: UUID; let kind: String; let accountId: UUID; let bookedOn: String; let amountKopecks: Int64
        let budgetId: UUID?
    }
    private struct MovementReversal: Encodable {
        let id: UUID; let reversesId: UUID; let bookedOn: String; let reason: String
    }
    private struct Operation: Encodable {
        let id: UUID; let kind: String; let bookedOn: String; let amountKopecks: Int64?
        let fromAccountId: UUID?; let toAccountId: UUID?; let reversesId: UUID?; let reason: String?; let budgetId: UUID?
    }

    private var personalMovement: Bool { ["contribution", "release", "spend"].contains(kind) }
    private var canSubmit: Bool {
        if kind == "reversal" { return reversal != nil && !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return account != nil && RubleAmount.kopecks(amount) != nil && (kind != "transfer" || (destination != nil && destination != account))
    }

    var body: some View {
        Form {
            Picker("Движение", selection: $kind) {
                Text(space.mode == "bank" ? "Фактический взнос" : "Зарезервировать деньги").tag("contribution")
                if space.mode == "bank" {
                    Text("Доход").tag("income")
                    Text("Расход").tag("expense")
                    if accounts.count > 1 { Text("Перевод между общими счетами").tag("transfer") }
                } else {
                    Text("Трата из моего резерва").tag("spend")
                    Text("Снять мой резерв").tag("release")
                }
                Text("Отмена записи").tag("reversal")
            }
            if kind == "reversal" {
                Picker("Операция", selection: $reversal) {
                    Text("Выберите").tag(nil as UUID?)
                    ForEach(operations.filter { operation in
                        ["income", "expense", "transfer", "adjustment", "family-movement"].contains(operation.kind)
                            && operation.familyMovement != "payout"
                            && !operations.contains(where: { $0.reversesId == operation.id })
                    }) { row in
                        Text("\(row.bookedOn) · \(row.title) · \(RubleAmount.label(row.amountKopecks))").tag(Optional(row.id))
                    }
                }
                TextField("Причина отмены", text: $reason)
                if space.mode == "bank" && operations.first(where: { $0.id == reversal })?.familyMovement == "contribution" {
                    Text("Сохраните отмену после фактического обратного перевода.").font(.footnote)
                }
            } else {
                choice(personalMovement ? "Мой счёт" : "Общий счёт", from: personalMovement ? personalAccounts : accounts,
                       selected: $account)
                if kind == "transfer" { choice("На счёт", from: accounts, selected: $destination) }
                if kind == "expense" || kind == "spend" {
                    Picker("Бюджет", selection: $budget) {
                        Text("Нераспределённое").tag(nil as UUID?)
                        ForEach(budgets) { Text($0.name).tag(Optional($0.id)) }
                    }
                }
                TextField("Сумма в ₽", text: $amount).keyboardType(.decimalPad)
            }
            DatePicker("Дата", selection: $date, in: ...Date(), displayedComponents: .date)
            if let message { Text(message) }
            if kind == "contribution" && space.mode == "bank" {
                Text("Сохраните взнос после того, как перевод выполнен в банке.").font(.footnote)
            }
            FamilySubmit(title: "Записать", enabled: canSubmit) {
                try await submit()
                done()
            }
        }
        .navigationTitle("Движение по счёту")
        .onChange(of: kind) { _, _ in account = nil; destination = nil }
        .task {
            do {
                let result = try await session.ledgerRequest(personal, resource: "accounts")
                personalAccounts = try JSONDecoder().decode(FamilyAccounts.self, from: result).accounts
            } catch { message = FamilyFormat.error(error) }
        }
    }

    private func choice(_ label: String, from options: [FamilyAccount], selected: Binding<UUID?>) -> some View {
        Picker(label, selection: selected) {
            Text("Выберите счёт").tag(nil as UUID?)
            ForEach(options) { Text($0.name).tag(Optional($0.id)) }
        }
    }

    private func submit() async throws {
        let bookedOn = FamilyFormat.date(date)
        let amount = RubleAmount.kopecks(amount)
        if personalMovement, let account, let amount {
            try await session.familyPost("families/\(space.id.uuidString)/movements",
                Movement(id: id, kind: kind, accountId: account, bookedOn: bookedOn, amountKopecks: amount,
                    budgetId: kind == "spend" ? budget : nil))
        } else if kind == "reversal", let reversal, operations.first(where: { $0.id == reversal })?.familyMovement != nil {
            try await session.familyPost("families/\(space.id.uuidString)/movements/reverse",
                MovementReversal(id: id, reversesId: reversal, bookedOn: bookedOn, reason: reason))
        } else {
            try await session.familyPost("spaces/\(space.id.uuidString)/operations",
                Operation(id: id, kind: kind, bookedOn: bookedOn, amountKopecks: kind == "reversal" ? nil : amount,
                    fromAccountId: ["expense", "transfer"].contains(kind) ? account : nil,
                    toAccountId: kind == "income" ? account : (kind == "transfer" ? destination : nil),
                    reversesId: kind == "reversal" ? reversal : nil, reason: kind == "reversal" ? reason : nil,
                    budgetId: kind == "expense" ? budget : nil))
        }
    }
}

struct FamilyBudgetForm: View {
    let session: MobileSession
    let space: MobileSpace
    let overview: BudgetOverviewResponse
    let done: () -> Void
    @State private var id = UUID()
    @State private var name = ""
    @State private var budget: UUID?
    @State private var amount = ""

    private struct Allocation: Encodable { let id: UUID; let toBudgetId: UUID; let amountKopecks: Int64 }

    var body: some View {
        Form {
            Section("Новый бюджет") {
                TextField("Название", text: $name)
                FamilySubmit(title: "Создать", enabled: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    try await session.familyPost("spaces/\(space.id.uuidString)/budgets", ["id": id.uuidString, "name": name])
                    done()
                }
            }
            if !overview.budgets.isEmpty {
                Section("Выделить средства") {
                    Picker("Бюджет", selection: $budget) {
                        Text("Выберите").tag(nil as UUID?)
                        ForEach(overview.budgets) { Text($0.name).tag(Optional($0.id)) }
                    }
                    TextField("Сумма в ₽", text: $amount).keyboardType(.decimalPad)
                    FamilySubmit(title: "Выделить", enabled: budget != nil && RubleAmount.kopecks(amount) != nil) {
                        guard let budget, let kopecks = RubleAmount.kopecks(amount) else { return }
                        try await session.familyPost("spaces/\(space.id.uuidString)/budgets/allocations",
                            Allocation(id: id, toBudgetId: budget, amountKopecks: kopecks))
                        done()
                    }
                }
            }
        }
        .navigationTitle("Общие бюджеты")
    }
}
