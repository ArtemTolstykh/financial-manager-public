import SwiftUI

struct FamilyPlanForm: View {
    let session: MobileSession
    let space: MobileSpace
    let members: [FamilyMemberRow]
    let summary: FamilySummary
    let done: () -> Void
    @State private var goal = ""
    @State private var rows: [Row] = []

    private struct Row: Identifiable {
        let id: UUID
        let login: String
        var method: String
        var amount: String
    }

    private struct Rule: Encodable {
        let memberId: UUID
        let fixedKopecks: Int64?
        let basisPoints: Int64?
    }

    private struct Command: Encodable {
        let month: String
        let version: Int
        let goalKopecks: Int64
        let rules: [Rule]
    }

    private var command: Command? {
        guard let total = RubleAmount.kopecks(goal), !rows.isEmpty else { return nil }
        var rules: [Rule] = []
        for row in rows {
            let input = row.amount.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = ["0", "0.0", "0,0", "0.00", "0,00"].contains(input) ? 0 : RubleAmount.kopecks(input)
            guard let value, row.method == "fixed" || value <= 10_000 else { return nil }
            rules.append(Rule(memberId: row.id, fixedKopecks: row.method == "fixed" ? value : nil,
                              basisPoints: row.method == "percent" ? value : nil))
        }
        let fixed = rules.reduce(Decimal.zero) { $0 + Decimal($1.fixedKopecks ?? 0) }
        guard fixed <= Decimal(total), rules.contains(where: { $0.basisPoints != nil }) || fixed == Decimal(total) else { return nil }
        return Command(month: summary.month, version: summary.version + 1, goalKopecks: total, rules: rules)
    }

    var body: some View {
        Form {
            Section("Месяц \(summary.month.prefix(7))") {
                TextField("Общая цель в ₽", text: $goal).keyboardType(.decimalPad)
            }
            ForEach($rows) { $row in
                Section(row.login) {
                    Picker("Правило", selection: $row.method) {
                        Text("Фиксированная сумма").tag("fixed")
                        Text("Процент от дохода").tag("percent")
                    }
                    TextField(row.method == "fixed" ? "Сумма в ₽" : "Процент", text: $row.amount)
                        .keyboardType(.decimalPad)
                }
            }
            Text("Если у всех фиксированные взносы, их сумма должна совпасть с общей целью. Процент рассчитывается для каждого по его личному журналу доходов.")
                .font(.footnote)
            FamilySubmit(title: "Сохранить план", enabled: command != nil) {
                guard let command else { return }
                try await session.familyPost("families/\(space.id.uuidString)/plans", command)
                done()
            }
        }
        .navigationTitle("План взносов")
        .onAppear {
            goal = summary.goalKopecks.map { Self.number($0) } ?? ""
            rows = members.filter { $0.role != "observer" }.map { member in
                let rule = summary.members.first { $0.id == member.id }
                if let points = rule?.basisPoints {
                    return Row(id: member.id, login: member.login, method: "percent", amount: Self.number(Int64(points)))
                }
                return Row(id: member.id, login: member.login, method: "fixed", amount: rule?.fixedKopecks.map { Self.number($0) } ?? "")
            }
        }
    }

    private static func number(_ kopecks: Int64) -> String {
        NSDecimalNumber(decimal: Decimal(kopecks) / 100).stringValue
    }
}

struct FamilyClosureForm: View {
    let session: MobileSession
    let personal: LedgerScope
    let space: MobileSpace
    let members: [FamilyMemberRow]
    let done: () -> Void
    @State private var id = UUID()
    @State private var date = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var action = "carry"
    @State private var amounts: [UUID: String] = [:]
    @State private var closures: [Closure] = []
    @State private var accounts: [FamilyAccount] = []
    @State private var choices: [UUID: UUID] = [:]
    @State private var message: String?

    private struct Payout: Codable { let memberId: UUID; let amountKopecks: Int64 }
    private struct Proposal: Codable, Identifiable {
        let id: UUID
        let month: String
        let action: String
        let payouts: [Payout]
    }
    private struct Closure: Decodable, Identifiable {
        let plan: Proposal
        let amountKopecks: Decimal
        let approved: [UUID]
        let closed: Bool
        var id: UUID { plan.id }
    }
    private struct Vote: Encodable { let accountId: UUID? }

    private var manages: Bool { ["owner", "admin"].contains(space.role ?? "") }
    private var writers: [FamilyMemberRow] { members.filter { $0.role != "observer" } }
    private var prefix: String { "families/\(space.id.uuidString)/closures" }
    private var payouts: [Payout]? {
        var payouts: [Payout] = []
        for member in writers {
            guard let text = amounts[member.id], !text.isEmpty else { continue }
            guard let amount = RubleAmount.kopecks(text) else { return nil }
            payouts.append(Payout(memberId: member.id, amountKopecks: amount))
        }
        return payouts.isEmpty ? nil : payouts
    }

    var body: some View {
        Form {
            if manages {
                Section("Предложить решение") {
                    DatePicker("Месяц", selection: $date, in: ...Date(), displayedComponents: .date)
                    Picker("Остаток", selection: $action) {
                        Text("Перенести").tag("carry")
                        Text(space.mode == "bank" ? "Распределить по счетам" : "Снять резерв у участников").tag("distribute")
                    }
                    if action == "distribute" {
                        ForEach(writers) { member in
                            TextField("\(member.login), ₽", text: Binding(get: { amounts[member.id, default: ""] },
                                set: { amounts[member.id] = $0 })).keyboardType(.decimalPad)
                        }
                    }
                    FamilySubmit(title: "Предложить", enabled: action == "carry" || payouts != nil) {
                        let proposal = Proposal(id: id, month: FamilyFormat.month(date), action: action,
                            payouts: action == "carry" ? [] : payouts ?? [])
                        try await session.familyPost(prefix, proposal)
                        id = UUID()
                        try await refreshClosures()
                    }
                }
            }
            ForEach(closures) { item in
                Section(item.plan.month) {
                    LabeledContent("Остаток на конец месяца", value: RubleAmount.label(item.amountKopecks))
                    Text(item.plan.action == "carry" ? "Перенос на следующий месяц" : "Распределение остатка")
                    ForEach(item.plan.payouts, id: \.memberId) { payout in
                        let login = members.first { $0.id == payout.memberId }?.login ?? "Участник"
                        LabeledContent(login, value: RubleAmount.label(Decimal(payout.amountKopecks)))
                    }
                    if item.closed {
                        Text("Закрыт")
                    } else {
                        Text("Подтверждения · \(item.approved.count) из \(writers.count)")
                        if space.mode == "bank" && needsAccount(item) {
                            Picker("Мой счёт для выплаты, если она указана выше", selection: Binding(
                                get: { choices[item.id] }, set: { choices[item.id] = $0 })) {
                                Text("Без выплаты мне").tag(nil as UUID?)
                                ForEach(accounts) { Text($0.name).tag(Optional($0.id)) }
                            }
                        }
                        FamilySubmit(title: "Согласиться", enabled: space.mode != "bank" || !needsAccount(item) || choices[item.id] != nil) {
                            try await session.familyPost(prefix + "/\(item.id.uuidString)/approve", Vote(accountId: choices[item.id]))
                            try await refreshClosures()
                        }
                        if manages {
                            FamilySubmit(title: space.mode == "bank" && item.plan.action == "distribute"
                                         ? "Подтвердить выполненные переводы и закрыть" : "Подтвердить и закрыть",
                                         enabled: item.approved.count == writers.count) {
                                try await session.familyPost(prefix + "/\(item.id.uuidString)/confirm", ["confirmed": true])
                                done()
                            }
                        }
                    }
                }
            }
            if let message { Text(message) }
        }
        .navigationTitle("Закрытие месяца")
        .task {
            do {
                try await refreshClosures()
                if space.mode == "bank" {
                    let result = try await session.ledgerRequest(personal, resource: "accounts")
                    accounts = try JSONDecoder().decode(FamilyAccounts.self, from: result).accounts
                }
            } catch { message = FamilyFormat.error(error) }
        }
    }

    private func refreshClosures() async throws {
        closures = try await session.familyRead(prefix)
    }

    private func needsAccount(_ closure: Closure) -> Bool {
        guard let member = writers.first(where: { $0.isCurrent }) else { return false }
        return closure.plan.payouts.contains { $0.memberId == member.id }
    }
}
