import SwiftUI

private struct PurchaseRecord: Decodable, Identifiable {
    struct Obligation: Decodable, Identifiable {
        let memberId: UUID
        let direction: String
        let originalKopecks: Decimal
        let remainingKopecks: Decimal
        var id: String { memberId.uuidString + direction }
    }

    struct ViewData: Decodable {
        struct Line: Decodable, Identifiable {
            struct Part: Decodable, Identifiable {
                let quantity: Decimal
                let memberId: UUID?
                let amountKopecks: Decimal
                var id: String { memberId?.uuidString ?? "family" }
            }
            let row: Int
            let name: String
            let category: String?
            let parts: [Part]
            var id: Int { row }
        }
        let id: UUID
        let payerId: UUID
        let paidFromFamily: Bool
        let bookedOn: String
        let totalKopecks: Decimal
        let familyKopecks: Decimal
        let lines: [Line]
    }
    let purchase: ViewData
    let ownPurchase: ViewData?
    let obligations: [Obligation]
    let refundedKopecks: Decimal
    let canRefund: Bool
    var id: UUID { purchase.id }
}

struct ProductAssignment: Decodable {
    let productKey: String
    let family: Bool?
    let category: String?
    let budgetId: UUID?

    static func key(_ name: String) -> String {
        name.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

struct ReceiptFamilySelection: View {
    let session: MobileSession
    let personal: LedgerScope
    let receipt: ReceiptDraft
    let done: () -> Void
    @State private var spaces: [MobileSpace] = []
    @State private var message: String?

    var body: some View {
        List {
            if let message { Text(message) }
            ForEach(spaces) { space in
                NavigationLink(space.name ?? "Семейный счёт") {
                    ReceiptFamilyForm(session: session, personal: personal, space: space, receipt: receipt, done: done)
                }
            }
        }
        .navigationTitle("Семейный счёт")
        .task {
            do {
                let all: [MobileSpace] = try await session.familyRead("spaces")
                spaces = all.filter { $0.kind == "family" && $0.role != "observer" }
                if spaces.isEmpty { message = "Нет семейного счета с правом записи." }
            } catch { message = FamilyFormat.error(error) }
        }
    }
}

private struct ReceiptFamilyForm: View {
    private struct Setup {
        let members: [FamilyMemberRow]
        let bank: [FamilyAccount]
        let personal: [FamilyAccount]
        let budgets: [BudgetSummary]
        let rules: [ProductAssignment]
    }
    let session: MobileSession
    let personal: LedgerScope
    let space: MobileSpace
    let receipt: ReceiptDraft
    let done: () -> Void
    @State private var setup: Setup?
    @State private var message: String?

    var body: some View {
        Group {
            if let setup {
                SharedPurchaseForm(session: session, path: "families/\(space.id.uuidString)/purchases",
                    supportsFamilyPayment: space.mode == "bank", members: setup.members, bankAccounts: setup.bank,
                    privateAccounts: setup.personal, budgets: setup.budgets, rules: setup.rules,
                    receipt: receipt, receiptScope: personal, familyID: space.id, done: done)
            } else if let message { Text(message) }
            else { ProgressView() }
        }
        .task {
            do {
                let family = "families/\(space.id.uuidString)"
                let shared = "spaces/\(space.id.uuidString)"
                let members: [FamilyMemberRow] = try await session.familyRead(family + "/members")
                let accounts: FamilyAccounts = try await session.familyRead(shared + "/accounts")
                let mine: FamilyAccounts = try await session.familyRead("spaces/\(personal.spaceID.uuidString)/accounts")
                let overview: BudgetOverviewResponse = try await session.familyRead(shared + "/budgets")
                let rules: [ProductAssignment] = try await session.familyRead(family + "/purchases/rules")
                setup = Setup(members: members.filter { $0.role != "observer" }, bank: accounts.accounts,
                              personal: mine.accounts, budgets: overview.budgets, rules: rules)
            } catch { message = FamilyFormat.error(error) }
        }
    }
}

struct SharedPurchasesView: View {
    let session: MobileSession
    let personal: LedgerScope
    let space: MobileSpace
    let members: [FamilyMemberRow]
    let accounts: [FamilyAccount]
    let budgets: [BudgetSummary]
    @Environment(\.dismiss) private var dismiss
    @State private var records: [PurchaseRecord] = []
    @State private var privateAccounts: [FamilyAccount] = []
    @State private var rules: [ProductAssignment] = []
    @State private var message: String?
    @State private var adding = false
    @State private var payment: Payment?
    @State private var refund: PurchaseRecord?

    private struct Payment: Identifiable {
        let id = UUID()
        let purchase: UUID
        let obligation: PurchaseRecord.Obligation
    }

    private var path: String { "families/\(space.id.uuidString)/purchases" }
    private var writer: Bool { space.role != "observer" }
    private var actor: UUID? { members.first(where: { $0.isCurrent })?.id }

    var body: some View {
        List {
            if writer {
                Button("Добавить покупку") { adding = true }.accessibilityIdentifier("add-shared-purchase")
            }
            if let message { Text(message).font(.footnote) }
            ForEach(records) { record in
                let purchase = record.ownPurchase ?? record.purchase
                Section(purchase.bookedOn) {
                    LabeledContent("Плательщик", value: name(purchase.payerId))
                    LabeledContent(purchase.paidFromFamily ? "Оплата с общего счёта" : "Учтено по чеку",
                                   value: RubleAmount.label(purchase.totalKopecks))
                    LabeledContent("Общая часть") {
                        Text(RubleAmount.label(purchase.familyKopecks))
                            .accessibilityIdentifier("purchase-family-share")
                    }
                    if record.refundedKopecks > 0 {
                        LabeledContent("Возвращено магазином", value: RubleAmount.label(record.refundedKopecks))
                    }
                    DisclosureGroup("Позиции") {
                        ForEach(purchase.lines) { line in
                            Text(line.name)
                            ForEach(line.parts) { part in
                                let title = part.memberId.map(name) ?? "Семейный бюджет"
                                LabeledContent("\(title) · \(part.quantity.formatted())", value: RubleAmount.label(part.amountKopecks))
                            }
                        }
                    }
                    ForEach(record.obligations) { debt in
                        let label = debt.direction == "to_family" ? "На общий счёт" : "С общего счёта"
                        LabeledContent("\(label) · \(name(debt.memberId))", value: RubleAmount.label(debt.remainingKopecks))
                        if writer, space.mode == "bank", debt.remainingKopecks > 0,
                           debt.direction == "to_family" || actor == debt.memberId {
                            Button("Записать выполненный перевод") {
                                payment = Payment(purchase: record.id, obligation: debt)
                            }
                        }
                    }
                    if record.canRefund {
                        Button("Записать возврат товара") { refund = record }
                    }
                }
            }
        }
        .navigationTitle("Покупки и компенсации")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Закрыть") { dismiss() }.accessibilityIdentifier("close-family-purchases")
            }
        }
        .refreshable { await load() }
        .task { await load() }
        .sheet(isPresented: $adding, onDismiss: { Task { await load() } }) {
            NavigationStack {
                SharedPurchaseForm(session: session, path: path, supportsFamilyPayment: space.mode == "bank",
                    members: members.filter { $0.role != "observer" }, bankAccounts: accounts,
                    privateAccounts: privateAccounts, budgets: budgets, rules: rules, done: { adding = false })
            }
        }
        .sheet(item: $payment, onDismiss: { Task { await load() } }) { payment in
            NavigationStack {
                PurchasePaymentForm(session: session, path: path, purchaseId: payment.purchase, obligation: payment.obligation,
                                    accounts: privateAccounts, done: { self.payment = nil })
            }
        }
        .sheet(item: $refund, onDismiss: { Task { await load() } }) { record in
            NavigationStack {
                PurchaseRefundForm(session: session, path: path, purchase: record.ownPurchase ?? record.purchase,
                                   members: members, done: { refund = nil })
            }
        }
    }

    private func name(_ id: UUID) -> String { members.first(where: { $0.id == id })?.login ?? "Участник" }

    private func load() async {
        do {
            records = try await session.familyRead(path)
            if writer {
                rules = try await session.familyRead(path + "/rules")
                let data = try await session.ledgerRequest(personal, resource: "accounts")
                privateAccounts = try JSONDecoder().decode(FamilyAccounts.self, from: data).accounts
            }
            message = nil
        } catch {
            records = []
            message = FamilyFormat.error(error)
        }
    }
}

private struct PurchaseRefundForm: View {
    let session: MobileSession
    let path: String
    let purchase: PurchaseRecord.ViewData
    let members: [FamilyMemberRow]
    let done: () -> Void
    @State private var choice: String?
    @State private var quantity = ""
    @State private var amount = ""
    @State private var date = Date()
    @State private var id = UUID()

    private struct Option: Identifiable {
        let row: Int
        let name: String
        let part: PurchaseRecord.ViewData.Line.Part
        var id: String { "\(row)/\(part.id)" }
    }

    private struct Command: Encodable {
        let id: UUID
        let purchaseId: UUID
        let row: Int
        let memberId: UUID?
        let quantity: Decimal
        let amountKopecks: Int64
        let bookedOn: String
    }

    private var options: [Option] {
        purchase.lines.flatMap { line in line.parts.map { Option(row: line.row, name: line.name, part: $0) } }
    }

    private var selected: Option? { options.first { $0.id == choice } }

    var body: some View {
        Form {
            Picker("Позиция", selection: $choice) {
                Text("Выберите").tag(nil as String?)
                ForEach(options) { option in
                    Text("\(option.name) · \(recipient(option.part.memberId))").tag(Optional(option.id))
                }
            }
            TextField("Возвращено, количество", text: $quantity).keyboardType(.decimalPad)
            TextField("Возвращено, ₽", text: $amount).keyboardType(.decimalPad)
            DatePicker("Дата возврата", selection: $date, in: ...Date(), displayedComponents: .date)
            FamilySubmit(title: "Сохранить возврат", enabled: selected != nil && PurchaseQuantity.parse(quantity) != nil
                         && RubleAmount.kopecks(amount) != nil) {
                guard let selected, let units = PurchaseQuantity.parse(quantity), let kopecks = RubleAmount.kopecks(amount) else { return }
                try await session.familyPost(path + "/refunds", Command(id: id, purchaseId: purchase.id, row: selected.row,
                    memberId: selected.part.memberId, quantity: units, amountKopecks: kopecks, bookedOn: FamilyFormat.date(date)))
                done()
            }
        }
        .navigationTitle("Возврат товара")
        .onChange(of: choice) { _, _ in
            guard let selected else { return }
            quantity = NSDecimalNumber(decimal: selected.part.quantity).stringValue
            amount = NSDecimalNumber(decimal: selected.part.amountKopecks / 100).stringValue
        }
    }

    private func recipient(_ id: UUID?) -> String {
        guard let id else { return "Семейный бюджет" }
        return members.first { $0.id == id }?.login ?? "Участник"
    }
}

private struct PurchasePaymentForm: View {
    let session: MobileSession
    let path: String
    let purchaseId: UUID
    let obligation: PurchaseRecord.Obligation
    let accounts: [FamilyAccount]
    let done: () -> Void
    @State private var id = UUID()
    @State private var account: UUID?
    @State private var amount = ""
    @State private var date = Date()

    struct Command: Encodable {
        let id: UUID
        let purchaseId: UUID
        let memberId: UUID
        let direction: String
        let accountId: UUID
        let bookedOn: String
        let amountKopecks: Int64
    }

    var body: some View {
        Form {
            LabeledContent("К погашению", value: RubleAmount.label(obligation.remainingKopecks))
            Picker("Мой счёт", selection: $account) {
                Text("Выберите счёт").tag(nil as UUID?)
                ForEach(accounts) { Text($0.name).tag(Optional($0.id)) }
            }
            TextField("Сумма в ₽", text: $amount).keyboardType(.decimalPad)
            DatePicker("Дата перевода", selection: $date, in: ...Date(), displayedComponents: .date)
            FamilySubmit(title: "Сохранить перевод", enabled: account != nil && RubleAmount.kopecks(amount) != nil) {
                guard let account, let paid = RubleAmount.kopecks(amount) else { return }
                let command = Command(id: id, purchaseId: purchaseId, memberId: obligation.memberId, direction: obligation.direction,
                    accountId: account, bookedOn: FamilyFormat.date(date), amountKopecks: paid)
                try await session.familyPost(path + "/settlements", command)
                done()
            }
        }
        .navigationTitle("Компенсация")
        .onAppear {
            amount = NSDecimalNumber(decimal: obligation.remainingKopecks / 100).stringValue
            if accounts.count == 1 { account = accounts.first?.id }
        }
    }
}

private struct SharedPurchaseForm: View {
    let session: MobileSession
    let path: String
    let supportsFamilyPayment: Bool
    let members: [FamilyMemberRow]
    let bankAccounts: [FamilyAccount]
    let privateAccounts: [FamilyAccount]
    let budgets: [BudgetSummary]
    let rules: [ProductAssignment]
    var receipt: ReceiptDraft?
    var receiptScope: LedgerScope?
    var familyID: UUID?
    let done: () -> Void
    @State private var id = UUID()
    @State private var lines = [Line()]
    @State private var date = Date()
    @State private var paidFromFamily = false
    @State private var payer: UUID?
    @State private var account: UUID?
    @State private var remember = true
    @State private var paymentChoice: String?
    @State private var seeded = false
    @State private var preview: PurchaseRecord.ViewData?

    private struct Part: Identifiable {
        let id = UUID()
        var quantity = "1"
        // Empty means shared, while "unassigned" keeps a learned personal destination open.
        var member = ""
    }
    private struct Line: Identifiable {
        let id = UUID()
        var name = ""
        var quantity = "1"
        var total = ""
        var category = ""
        var budget: UUID?
        var parts = [Part()]
    }
    private struct PartCommand: Encodable { let quantity: Decimal; let memberId: UUID? }
    private struct LineCommand: Encodable {
        let name: String
        let quantity: Decimal
        let totalKopecks: Int64
        let category: String?
        let budgetId: UUID?
        let parts: [PartCommand]
    }
    private struct Command: Encodable {
        let id: UUID
        let accountId: UUID
        let payerId: UUID
        let paidFromFamily: Bool
        let bookedOn: String
        let totalKopecks: Int64
        let lines: [LineCommand]
        let rememberRules: Bool
        let receiptId: UUID?
        let existingPaymentId: UUID?
        let separatePayment: Bool
    }

    private struct MemberTotal: Identifiable {
        let id: UUID
        let amount: Decimal
    }

    private var memberTotals: [MemberTotal] {
        var totals: [UUID: Decimal] = [:]
        for line in preview?.lines ?? [] {
            for part in line.parts {
                if let id = part.memberId { totals[id, default: 0] += part.amountKopecks }
            }
        }
        return totals.map { MemberTotal(id: $0.key, amount: $0.value) }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private var availableAccounts: [FamilyAccount] { paidFromFamily ? bankAccounts : privateAccounts }
    private var actor: UUID? { members.first(where: { $0.isCurrent })?.id }
    private var command: Command? {
        guard let account, let payer = paidFromFamily ? payer : actor, receipt == nil || paymentChoice != nil else { return nil }
        var rowCommands: [LineCommand] = []
        var total: Int64 = 0
        for line in lines {
            guard !line.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let price = line.total == "0" ? 0 : RubleAmount.kopecks(line.total),
                  let quantity = PurchaseQuantity.parse(line.quantity) else { return nil }
            var parts: [PartCommand] = []
            for part in line.parts {
                guard let count = PurchaseQuantity.parse(line.parts.count == 1 ? line.quantity : part.quantity), part.member != "unassigned" else { return nil }
                parts.append(PartCommand(quantity: count, memberId: UUID(uuidString: part.member)))
            }
            guard parts.reduce(Decimal.zero, { $0 + $1.quantity }) == quantity else { return nil }
            let update = total.addingReportingOverflow(price)
            guard !update.overflow else { return nil }
            total = update.partialValue
            rowCommands.append(LineCommand(name: line.name, quantity: quantity, totalKopecks: price,
                                           category: line.category.isEmpty ? nil : line.category,
                                           budgetId: parts.contains(where: { $0.memberId == nil }) ? line.budget : nil, parts: parts))
        }
        guard !rowCommands.isEmpty else { return nil }
        return Command(id: receipt?.id ?? id, accountId: account, payerId: payer, paidFromFamily: paidFromFamily,
                       bookedOn: receipt?.bookedOn ?? FamilyFormat.date(date), totalKopecks: total, lines: rowCommands,
                       rememberRules: remember, receiptId: receipt?.id,
                       existingPaymentId: paymentChoice.flatMap(UUID.init(uuidString:)),
                       separatePayment: paymentChoice == "separate")
    }

    var body: some View {
        Form {
            Section("Оплата") {
                if supportsFamilyPayment {
                    Picker("Карта оплаты", selection: $paidFromFamily) {
                        Text("Личная").tag(false)
                        Text("Семейная").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("receipt-payment-source")
                }
                if paidFromFamily {
                    Picker("Кто расплатился", selection: $payer) {
                        Text("Выберите участника").tag(nil as UUID?)
                        ForEach(members) { Text($0.login).tag(Optional($0.id)) }
                    }
                }
                Picker("Счёт оплаты", selection: $account) {
                    Text("Выберите счёт").tag(nil as UUID?)
                    ForEach(availableAccounts) { Text($0.name).tag(Optional($0.id)) }
                }
                if let receipt, let receiptScope {
                    LabeledContent("Дата чека", value: receipt.bookedOn)
                    ReceiptPaymentPicker(session: session, scope: receiptScope, receiptID: receipt.id, accountID: account,
                        familyID: paidFromFamily ? familyID : nil, choice: $paymentChoice)
                } else {
                    DatePicker("Дата покупки", selection: $date, in: ...Date(), displayedComponents: .date)
                }
            }
            ForEach($lines) { $line in
                lineEditor($line)
            }
            if receipt == nil { Button("Добавить товар") { lines.append(Line()) } }
            Toggle("Запомнить категорию и назначение товаров", isOn: $remember)
            FamilySubmit(title: "Проверить суммы", enabled: command != nil) {
                guard let command else { return }
                let data = try await session.familyPost(path + "/preview", command)
                preview = try JSONDecoder().decode(PurchaseRecord.ViewData.self, from: data)
            }
            if let preview {
                LabeledContent("К оплате по чеку", value: RubleAmount.label(preview.totalKopecks))
                LabeledContent("Семейная часть", value: RubleAmount.label(preview.familyKopecks))
                ForEach(memberTotals) { total in
                    LabeledContent(members.first(where: { $0.id == total.id })?.login ?? "Участник",
                                   value: RubleAmount.label(total.amount))
                }
            }
            if receipt == nil { saveButton }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if receipt != nil {
                VStack(alignment: .leading) { saveButton }
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(.regularMaterial)
            }
        }
        .navigationTitle("Смешанная покупка")
        .onAppear {
            guard !seeded else { return }
            seeded = true
            payer = actor
            selectAccount()
            if let receipt {
                lines = (receipt.items ?? []).map { item in
                    let rule = rules.first { $0.productKey == ProductAssignment.key(item.name) }
                    return Line(name: item.name, quantity: NSDecimalNumber(decimal: item.quantity).stringValue,
                                total: NSDecimalNumber(decimal: Decimal(item.totalKopecks) / 100).stringValue,
                                category: rule?.category ?? "", budget: rule?.budgetId,
                                parts: [Part(member: rule?.family == false ? "unassigned" : "")])
                }
            }
        }
        .onChange(of: paidFromFamily) { _, _ in paymentChoice = nil; selectAccount() }
        .onChange(of: account) { _, _ in paymentChoice = nil }
        .onChange(of: commandSignature) { _, _ in preview = nil }
    }

    private var saveButton: some View {
        FamilySubmit(title: "Сохранить покупку", enabled: command != nil) {
            guard let command else { return }
            try await session.familyPost(path, command)
            done()
        }
    }

    @ViewBuilder private func lineEditor(_ line: Binding<Line>) -> some View {
        Section("Товар") {
            if receipt != nil {
                LabeledContent(line.wrappedValue.name, value: "\(line.wrappedValue.quantity) · \(line.wrappedValue.total) ₽")
            } else {
                TextField("Название", text: line.name)
                    .onChange(of: line.wrappedValue.name) { _, name in applyRule(name, to: line) }
                TextField("Количество", text: line.quantity).keyboardType(.decimalPad)
                TextField("Сумма строки в ₽", text: line.total).keyboardType(.decimalPad)
            }
            TextField("Категория", text: line.category)
            if line.wrappedValue.parts.contains(where: { $0.member.isEmpty }), !budgets.isEmpty {
                Picker("Семейный бюджет", selection: line.budget) {
                    Text("Без бюджета").tag(nil as UUID?)
                    ForEach(budgets) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            ForEach(line.parts) { part in
                Picker("Кому", selection: part.member) {
                    Text("Выберите участника").tag("unassigned")
                    Text("Семейный бюджет").tag("")
                    ForEach(members) { Text($0.login).tag($0.id.uuidString) }
                }
                .accessibilityIdentifier("purchase-assignee-\(line.wrappedValue.name)")
                if line.wrappedValue.parts.count > 1 {
                    TextField("Количество для участника", text: part.quantity).keyboardType(.decimalPad)
                    Button("Убрать часть", role: .destructive) {
                        let id = part.wrappedValue.id
                        line.wrappedValue.parts.removeAll { $0.id == id }
                    }
                }
            }
            if line.wrappedValue.parts.count < members.count + 1 {
                Button("Разделить количество") { line.wrappedValue.parts.append(Part(member: "unassigned")) }
            }
            if receipt == nil && lines.count > 1 {
                Button("Убрать товар", role: .destructive) {
                    let id = line.wrappedValue.id
                    lines.removeAll { $0.id == id }
                }
            }
        }
    }

    private var commandSignature: Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return command.flatMap { try? encoder.encode($0) }
    }

    private func applyRule(_ name: String, to line: Binding<Line>) {
        let key = ProductAssignment.key(name)
        guard let rule = rules.first(where: { $0.productKey == key }), line.wrappedValue.parts.count == 1 else { return }
        line.wrappedValue.parts[0].member = rule.family == false ? "unassigned" : ""
        if let category = rule.category { line.wrappedValue.category = category }
        line.wrappedValue.budget = rule.budgetId
    }

    private func selectAccount() {
        account = availableAccounts.count == 1 ? availableAccounts.first?.id : nil
    }

}

private enum PurchaseQuantity {
    static func parse(_ text: String) -> Decimal? {
        let value = text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let number = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")), number > 0 else { return nil }
        return number
    }
}
