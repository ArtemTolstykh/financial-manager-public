import AVFoundation
import Observation
import SwiftData
import SwiftUI
import VisionKit

@Model
final class PendingReceipt {
    @Attribute(.unique) var key: String
    var scopeKey: String
    var qr: String
    var amount: Int64
    var created: Date
    var rejected: Bool
    var serverID: UUID?

    init(key: String, scope: LedgerScope, qr: String, amount: Int64) {
        self.key = scope.key + "/" + key
        scopeKey = scope.key
        self.qr = qr
        self.amount = amount
        created = .now
        rejected = false
    }
}

struct ReceiptDraft: Decodable, Identifiable {
    struct Item: Decodable {
        let name: String
        let quantity: Decimal
        let totalKopecks: Int64
    }
    let id: UUID
    let amountKopecks: Int64
    let bookedOn: String
    let operationType: Int
    let state: String
    let issue: String?
    let items: [Item]?
    let fromMail: Bool?

    var status: String {
        switch state {
        case "ready": "Состав получен"
        case "posted": "Покупка учтена"
        case "review": issue == "details_mismatch" ? "Состав не сошёлся" : "Состав недоступен"
        case "waiting": issue == "limit" ? "Ожидает лимита сервиса" : "Ожидает повторного запроса"
        default: "Ожидает состав"
        }
    }
}

@MainActor
@Observable
final class ReceiptQueue {
    private struct Page: Decodable {
        let drafts: [ReceiptDraft]
        let nextBefore: String?
        let nextCursor: UUID?
    }
    private let context: ModelContext?
    private(set) var scope: LedgerScope?
    private(set) var pending: [PendingReceipt] = []
    private(set) var drafts: [ReceiptDraft] = []
    private(set) var canLoadMore = false
    private(set) var message: String?
    private var older: [ReceiptDraft] = []
    private var nextBefore: String?
    private var nextCursor: UUID?
    private var firstCursor: UUID?
    private var syncing = false

    init() {
        do {
            let container = try ModelContainer(for: PendingReceipt.self, configurations: ModelConfiguration("ReceiptQueue"))
            let context = ModelContext(container)
            context.autosaveEnabled = false
            self.context = context
        } catch { context = nil }
    }

    func activate(_ selected: LedgerScope?) {
        guard scope != selected else { return }
        scope = selected
        pending = []
        drafts = []
        older = []
        nextBefore = nil
        nextCursor = nil
        firstCursor = nil
        canLoadMore = false
        message = nil
        if let selected { loadPending(selected) }
    }

    func save(_ raw: String, for selected: LedgerScope) -> String {
        guard let values = parseReceiptQR(raw) else { return "Это не QR кассового чека." }
        if scope == nil { activate(selected) }
        guard scope == selected, let context else { return "Не удалось открыть локальную очередь." }
        do {
            let key = selected.key + "/" + values.key
            if let existing = try context.fetch(FetchDescriptor<PendingReceipt>(predicate: #Predicate { $0.key == key })).first {
                return existing.serverID == nil ? "Этот чек уже сохранён на телефоне." : "Этот чек уже есть в списке."
            }
            context.insert(PendingReceipt(key: values.key, scope: selected, qr: raw, amount: values.amount))
            try context.save()
            loadPending(selected)
            return "QR сохранён на телефоне."
        } catch {
            context.rollback()
            return "Не удалось сохранить QR."
        }
    }

    func run(_ selected: LedgerScope, session: MobileSession) async {
        activate(selected)
        while !Task.isCancelled && scope == selected {
            await sync(selected, session: session)
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
        }
    }

    func sync(_ selected: LedgerScope, session: MobileSession) async {
        guard !syncing && scope == selected else { return }
        syncing = true
        defer { syncing = false }
        do {
            try await sendPending(selected, session: session)
            try await refresh(selected, session: session)
            message = nil
        } catch is CancellationError {
        } catch {
            if scope == selected { message = "Нет связи с сервером чеков. Повторим автоматически." }
        }
    }

    func existingDraft(_ raw: String, for selected: LedgerScope) -> ReceiptDraft? {
        guard let parsed = parseReceiptQR(raw), let context, scope == selected else { return nil }
        let key = selected.key + "/" + parsed.key
        guard let record = try? context.fetch(FetchDescriptor<PendingReceipt>(predicate: #Predicate { $0.key == key })).first,
              let id = record.serverID else { return nil }
        return drafts.first { $0.id == id }
    }

    func loadMore(_ selected: LedgerScope, session: MobileSession) async {
        guard let nextBefore, let nextCursor, scope == selected else { return }
        do {
            let page = try await fetch(selected, session: session,
                query: [URLQueryItem(name: "before", value: nextBefore), URLQueryItem(name: "cursor", value: nextCursor.uuidString)])
            guard scope == selected, self.nextCursor == nextCursor else { return }
            older.append(contentsOf: page.drafts)
            drafts.append(contentsOf: page.drafts)
            updateCursor(page)
        } catch { message = FamilyFormat.error(error) }
    }

    struct Confirmation: Encodable {
        let accountId: UUID
        let existingPaymentId: UUID?
        let items: [ReceiptAllocation]
        let rememberRules: Bool
        let separatePayment: Bool
    }

    func confirm(_ draft: ReceiptDraft, input: Confirmation, selected: LedgerScope, session: MobileSession) async throws {
        let data = try await session.ledgerRequest(selected, resource: "receipts/\(draft.id.uuidString)/confirm",
            body: JSONEncoder().encode(input))
        let updated = try JSONDecoder().decode(ReceiptDraft.self, from: data)
        guard scope == selected else { throw CancellationError() }
        if let index = drafts.firstIndex(where: { $0.id == updated.id }) { drafts[index] = updated }
        if let index = older.firstIndex(where: { $0.id == updated.id }) { older[index] = updated }
    }

    private func loadPending(_ selected: LedgerScope) {
        let key = selected.key
        do {
            pending = try context?.fetch(FetchDescriptor<PendingReceipt>(predicate: #Predicate { $0.scopeKey == key && $0.serverID == nil },
                sortBy: [SortDescriptor(\.created)])) ?? []
        } catch { message = "Не удалось прочитать локальную очередь." }
    }

    private func sendPending(_ selected: LedgerScope, session: MobileSession) async throws {
        guard let context else { return }
        for item in pending.filter({ !$0.rejected }).prefix(10) {
            do {
                let data = try await session.ledgerRequest(selected, resource: "receipts",
                    body: JSONEncoder().encode(["qr": item.qr]))
                let accepted = try JSONDecoder().decode(ReceiptDraft.self, from: data)
                try Task.checkCancellation()
                guard scope == selected else { throw CancellationError() }
                item.serverID = accepted.id
                item.qr = ""
            } catch SessionError.rejected(let status) where status == 400 || status == 409 {
                item.rejected = true
                item.qr = ""
            }
            do { try context.save() }
            catch { context.rollback(); throw error }
            loadPending(selected)
        }
    }

    private func refresh(_ selected: LedgerScope, session: MobileSession) async throws {
        let page = try await fetch(selected, session: session, query: [])
        guard scope == selected else { throw CancellationError() }
        if page.nextCursor != firstCursor || older.isEmpty {
            older = []
            updateCursor(page)
        }
        firstCursor = page.nextCursor
        drafts = page.drafts + older
    }

    private func updateCursor(_ page: Page) {
        nextBefore = page.nextBefore
        nextCursor = page.nextCursor
        canLoadMore = nextCursor != nil
    }

    private func fetch(_ selected: LedgerScope, session: MobileSession, query: [URLQueryItem]) async throws -> Page {
        let data = try await session.authorizedRequest(path: "/api/v1/spaces/\(selected.spaceID.uuidString)/receipts", query: query)
        try Task.checkCancellation()
        return try JSONDecoder().decode(Page.self, from: data)
    }
}

struct ReceiptInbox: View {
    let queue: ReceiptQueue
    let session: MobileSession
    let scope: LedgerScope
    let ledger: OfflineLedger?
    let scanOnOpen: Bool
    @State private var showScanner = false
    @State private var message: String?
    @State private var duplicate: ReceiptDraft?
    @State private var showDuplicate = false

    var body: some View {
        List {
            Button("Сканировать чек", systemImage: "qrcode.viewfinder") { startCamera() }
                .accessibilityIdentifier("receipt-scan")
            #if DEBUG && targetEnvironment(simulator)
            if let text = ProcessInfo.processInfo.environment["FM_UI_RECEIPT_QR"] {
                Button("Считать тестовый QR") { save(text) }.accessibilityIdentifier("receipt-test-scan")
            }
            #endif
            if let message { Text(message).accessibilityIdentifier("receipt-message") }
            if let message = queue.message { Text(message).font(.footnote) }
            ReceiptMailStatus(session: session, scope: scope)
            if queue.scope == scope {
                ForEach(queue.pending) { item in
                    LabeledContent(RubleAmount.label(Decimal(item.amount))) {
                        Text(item.rejected ? "Нужно проверить QR" : "На телефоне")
                            .accessibilityIdentifier("receipt-local")
                    }
                }
                Section("На проверку") {
                    if queue.drafts.isEmpty { Text("Пока нет чеков") }
                    ForEach(queue.drafts) { item in
                        NavigationLink {
                            ReceiptDraftView(queue: queue, session: session, scope: scope, ledger: ledger, selected: item)
                        } label: {
                            LabeledContent(RubleAmount.label(Decimal(item.amountKopecks))) {
                                Text(item.status).accessibilityIdentifier("receipt-\(item.state)")
                                if item.fromMail == true { Text("Из почты").font(.caption) }
                            }
                        }
                        .accessibilityIdentifier("receipt-row-\(item.state)")
                    }
                    if queue.canLoadMore {
                        Button("Показать ещё") { Task { await queue.loadMore(scope, session: session) } }
                    }
                }
            }
        }
        .navigationTitle("Чеки")
        .task {
            if scanOnOpen && DataScannerViewController.isSupported { startCamera() }
        }
        .navigationDestination(isPresented: $showDuplicate) {
            if let duplicate {
                ReceiptDraftView(queue: queue, session: session, scope: scope, ledger: ledger, selected: duplicate)
            }
        }
        .sheet(isPresented: $showScanner, onDismiss: {
            if duplicate != nil { showDuplicate = true }
        }) {
            NavigationStack {
                ReceiptScanner { raw in
                    save(raw)
                    showScanner = false
                } onFailure: {
                    showScanner = false
                    message = "Не удалось запустить сканер. Проверьте доступ к камере."
                }
                .navigationTitle("QR кассового чека")
                .toolbar { Button("Закрыть") { showScanner = false } }
            }
        }
    }

    private func save(_ raw: String) {
        duplicate = queue.existingDraft(raw, for: scope)
        if !showScanner && duplicate != nil { showDuplicate = true }
        message = queue.save(raw, for: scope)
        Task { await queue.sync(scope, session: session) }
    }

    private func startCamera() {
        Task { @MainActor in
            guard DataScannerViewController.isSupported else {
                message = "Камера сканера недоступна на этом устройстве."
                return
            }
            let allowed = AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined
                ? await AVCaptureDevice.requestAccess(for: .video)
                : AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            guard allowed && DataScannerViewController.isAvailable else {
                message = "Проверьте доступ приложения к камере в настройках iPhone."
                return
            }
            showScanner = true
        }
    }
}

private struct ReceiptDraftView: View {
    let queue: ReceiptQueue
    let session: MobileSession
    let scope: LedgerScope
    let ledger: OfflineLedger?
    let selected: ReceiptDraft
    @State private var account: UUID?
    @State private var choice: String?
    @State private var rows: [Int: ReceiptAllocation] = [:]
    @State private var budgets: [BudgetSummary] = []
    @State private var remember = true
    @State private var chooseFamily = false

    private var item: ReceiptDraft { queue.drafts.first(where: { $0.id == selected.id }) ?? selected }
    private var accounts: [LedgerAccountChoice] { ledger?.scope == scope ? ledger?.accounts ?? [] : [] }

    var body: some View {
        Form {
            Section(item.bookedOn) {
                LabeledContent("Итого", value: RubleAmount.label(Decimal(item.amountKopecks)))
                Text(item.status)
                if item.state == "review" { Text("Сумму покупки можно учесть вручную в меню «Добавить».") }
            }
            if let items = item.items {
                Section("Позиции") {
                    ForEach(items.indices, id: \.self) { index in
                        let row = items[index]
                        DisclosureGroup {
                            if item.state == "ready" && item.operationType == 1 {
                                TextField("Категория", text: Binding(get: { rows[index]?.category ?? "" }, set: {
                                    rows[index, default: ReceiptAllocation(row: index)].category = $0.isEmpty ? nil : $0
                                }))
                                Picker("Личный бюджет", selection: Binding(get: { rows[index]?.budgetId }, set: {
                                    rows[index, default: ReceiptAllocation(row: index)].budgetId = $0
                                })) {
                                    Text("Без бюджета").tag(nil as UUID?)
                                    ForEach(budgets) { Text($0.name).tag(Optional($0.id)) }
                                }
                            }
                            NavigationLink("История товара") { ReceiptProductHistory(session: session, scope: scope, name: row.name) }
                        } label: {
                            LabeledContent("\(row.name) × \(row.quantity.formatted())",
                                           value: RubleAmount.label(Decimal(row.totalKopecks)))
                        }
                    }
                }
            }
            if item.state == "ready" && item.operationType == 1 {
                Picker("Счёт оплаты", selection: $account) {
                    Text("Выберите счёт").tag(nil as UUID?)
                    ForEach(accounts) { Text($0.name).tag(Optional($0.id)) }
                }
                ReceiptPaymentPicker(session: session, scope: scope, receiptID: item.id, accountID: account, choice: $choice)
                if !rows.isEmpty { Toggle("Запомнить назначения", isOn: $remember) }
                FamilySubmit(title: "Подтвердить покупку", enabled: account != nil && choice != nil) {
                    guard let account, let choice else { return }
                    let input = ReceiptQueue.Confirmation(accountId: account, existingPaymentId: UUID(uuidString: choice),
                        items: rows.values.filter { $0.category != nil || $0.budgetId != nil }.sorted { $0.row < $1.row },
                        rememberRules: remember, separatePayment: choice == "separate")
                    try await queue.confirm(item, input: input, selected: scope, session: session)
                }
                Button("Распределить с семьёй") { chooseFamily = true }
                    .accessibilityIdentifier("receipt-family-allocation")
            } else if item.state == "ready" && item.operationType == 2 {
                ReceiptReturnControls(session: session, scope: scope, receiptID: item.id) {
                    await queue.sync(scope, session: session)
                }
            } else if item.state == "ready" {
                Text("Этот тип операции сохранён для проверки.")
            }
        }
        .navigationTitle("Чек")
        .sheet(isPresented: $chooseFamily) {
            NavigationStack {
                ReceiptFamilySelection(session: session, personal: scope, receipt: item) {
                    chooseFamily = false
                    Task { await queue.sync(scope, session: session) }
                }
                .toolbar { Button("Закрыть") { chooseFamily = false } }
            }
        }
        .task(id: item.state) {
            guard item.state == "ready", let items = item.items else { return }
            do {
                let current: BudgetOverviewResponse = try await session.familyRead("spaces/\(scope.spaceID.uuidString)/budgets")
                budgets = current.budgets
                let saved: [ProductAssignment] = try await session.familyRead("spaces/\(scope.spaceID.uuidString)/receipts/rules")
                for (index, line) in items.enumerated() {
                    if let rule = saved.first(where: { $0.productKey == ProductAssignment.key(line.name) }), rows[index] == nil {
                        rows[index] = ReceiptAllocation(row: index, category: rule.category, budgetId: rule.budgetId)
                    }
                }
            } catch { }
        }
        .onChange(of: accounts.map(\.id), initial: true) { _, ids in
            if ids.count == 1, account == nil { account = ids.first }
        }
    }
}
