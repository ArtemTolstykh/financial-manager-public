import Foundation
import Observation
import SwiftData

struct LedgerScope: Hashable {
    let origin: URL
    let spaceID: UUID

    var key: String { "\(origin.absoluteString)/\(spaceID.uuidString)" }
}

struct LedgerAccountChoice: Codable, Identifiable {
    let id: UUID
    let name: String
}

struct LedgerCommand: Codable {
    let id: UUID
    let kind: String
    let bookedOn: String
    let amountKopecks: Int64
    let fromAccountId: UUID?
    let toAccountId: UUID?
    let budgetId: UUID?
    let categoryId: UUID?
    var incomePlan: IncomePlan? = nil
}

private struct QueuedRequest: Codable {
    let resource: String
    let body: Data
}

enum DeliveryStatus: String {
    case local, server, conflict

    var title: String {
        switch self {
        case .local: "Локально"
        case .server: "На сервере"
        case .conflict: "Конфликт"
        }
    }
}

@Model
final class QueuedLedgerOperation {
    @Attribute(.unique) var commandID: UUID
    var scopeKey: String
    var payload: Data
    var title: String
    var amountKopecks: Int64
    var queuedAt: Date
    var delivery: String

    init(scope: LedgerScope, id: UUID, amount: Int64, payload: Data, title: String) {
        commandID = id
        scopeKey = scope.key
        self.payload = payload
        self.title = title
        amountKopecks = amount
        queuedAt = Date()
        delivery = DeliveryStatus.local.rawValue
    }

    fileprivate var request: QueuedRequest {
        // P2-04 rows contain the operations body directly.
        (try? JSONDecoder().decode(QueuedRequest.self, from: payload)) ??
            QueuedRequest(resource: "operations", body: payload)
    }

    var isBudgetCommand: Bool { request.resource != "operations" }

    var income: LedgerCommand? {
        guard !isBudgetCommand, let command = try? JSONDecoder().decode(LedgerCommand.self, from: request.body),
              command.kind == "income" else { return nil }
        return command
    }

    var reversedID: UUID? {
        struct Reference: Decodable { let reversesId: UUID }
        return (try? JSONDecoder().decode(Reference.self, from: request.body))?.reversesId
    }
}

@Model
final class LedgerAccountSnapshot {
    @Attribute(.unique) var scopeKey: String
    var payload: Data

    init(scopeKey: String, payload: Data) {
        self.scopeKey = scopeKey
        self.payload = payload
    }
}

@MainActor
@Observable
final class OfflineLedger {
    private struct AccountList: Codable {
        let accounts: [LedgerAccountChoice]
    }

    private struct Receipt: Decodable {
        let id: UUID
    }

    let context: ModelContext?
    private(set) var scope: LedgerScope?
    private(set) var accounts: [LedgerAccountChoice] = []
    private(set) var hasLoadedAccounts = false
    private(set) var operations: [QueuedLedgerOperation] = []
    private(set) var budgetCatalog: BudgetCatalog?
    private(set) var incomeVersions: [IncomeVersion] = []
    private(set) var budgetChanges = 0
    private(set) var message: String?
    private(set) var syncDelayed = false
    private var workerRunning = false
    private var accountsRevision = 0

    init() {
        do {
            let container = try ModelContainer(for: QueuedLedgerOperation.self, LedgerAccountSnapshot.self)
            let localContext = ModelContext(container)
            localContext.autosaveEnabled = false
            context = localContext
        } catch {
            context = nil
        }
    }

    func activate(_ selected: LedgerScope?) {
        scope = selected
        accounts = []
        hasLoadedAccounts = false
        operations = []
        budgetCatalog = nil
        incomeVersions = []
        message = nil
        syncDelayed = false
        guard let selected else { return }
        do {
            guard let context else { throw CocoaError(.fileReadUnknown) }
            if let snapshot = try context.fetch(snapshots(for: selected.key)).first {
                accounts = try JSONDecoder().decode(AccountList.self, from: snapshot.payload).accounts
            }
            try publish(selected, context: context)
            if let snapshot = try context.fetch(snapshots(for: selected.key + "/budgets")).first {
                budgetCatalog = try JSONDecoder().decode(BudgetCatalog.self, from: snapshot.payload)
            }
            if let snapshot = try context.fetch(snapshots(for: selected.key + "/income")).first {
                incomeVersions = try JSONDecoder().decode([IncomeVersion].self, from: snapshot.payload)
            }
        } catch {
            message = "Не удалось открыть локальное хранилище."
        }
    }

    func enqueue(_ command: LedgerCommand, title: String, for selected: LedgerScope) -> Bool {
        enqueue(command, id: command.id, amount: command.amountKopecks, resource: "operations", title: title, for: selected)
    }

    func enqueue(_ command: some Encodable, id: UUID, amount: Int64 = 0, resource: String, title: String,
                 for selected: LedgerScope) -> Bool {
        guard selected == scope, let context else { return false }
        do {
            let encoder = JSONEncoder()
            let payload = try encoder.encode(QueuedRequest(resource: resource, body: encoder.encode(command)))
            if let prior = operations.first(where: { $0.commandID == id }) {
                guard prior.delivery == DeliveryStatus.conflict.rawValue, prior.income != nil else { return false }
                prior.payload = payload
                prior.amountKopecks = amount
                prior.delivery = DeliveryStatus.local.rawValue
            } else {
                context.insert(QueuedLedgerOperation(scope: selected, id: id, amount: amount, payload: payload, title: title))
            }
            try context.save()
        } catch {
            context.rollback()
            message = "Не удалось сохранить операцию на устройстве."
            return false
        }
        do {
            try publish(selected, context: context)
        } catch {
            message = "Операция сохранена. Не удалось обновить список."
        }
        return true
    }

    func refreshBudgetCatalog(_ selected: LedgerScope, session: MobileSession) async throws {
        let overview = try await session.ledgerRequest(selected, resource: "budgets")
        let categories = try await session.ledgerRequest(selected, resource: "categories")
        let catalog = try BudgetCatalog(overview: JSONDecoder().decode(BudgetOverviewResponse.self, from: overview),
                                        categories: JSONDecoder().decode([BudgetCategory].self, from: categories))
        try Task.checkCancellation()
        guard scope == selected else { throw CancellationError() }
        budgetCatalog = catalog
        if let context {
            do {
                try saveSnapshot(JSONEncoder().encode(catalog), key: selected.key + "/budgets", context: context)
            } catch {
                context.rollback()
            }
        }
    }

    func refreshIncome(_ selected: LedgerScope, session: MobileSession) async throws {
        let data = try await session.ledgerRequest(selected, resource: "income/catalog")
        let versions = try JSONDecoder().decode([IncomeVersion].self, from: data)
        try Task.checkCancellation()
        guard scope == selected else { throw CancellationError() }
        incomeVersions = versions
        if let context {
            do { try saveSnapshot(data, key: selected.key + "/income", context: context) }
            catch { context.rollback() }
        }
    }

    func run(for selected: LedgerScope, session: MobileSession) async {
        guard let context else { return }
        while workerRunning {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        guard scope == selected, !Task.isCancelled else { return }
        workerRunning = true
        defer { workerRunning = false }

        var loadedAccountsRevision: Int?
        var delay = 1
        while scope == selected, session.ledgerScope == selected, !Task.isCancelled {
            do {
                let delivered = try await flush(selected, session: session, context: context)
                let revision = accountsRevision
                if loadedAccountsRevision != revision || delivered {
                    loadedAccountsRevision = nil
                    try await loadAccounts(selected, revision: revision, session: session, context: context)
                    loadedAccountsRevision = revision
                }
                if scope == selected { syncDelayed = false }
                delay = 1
            } catch {
                context.rollback()
                if !Task.isCancelled, scope == selected { syncDelayed = true }
                delay = min(delay * 2, 16)
            }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }

    func recordCreatedAccount(_ account: LedgerAccountChoice, for selected: LedgerScope) {
        guard scope == selected else { return }
        accountsRevision += 1
        if !accounts.contains(where: { $0.id == account.id }) {
            accounts.append(account)
        }
        guard let context else { return }
        do {
            try saveSnapshot(JSONEncoder().encode(AccountList(accounts: accounts)), key: selected.key, context: context)
        } catch {
            context.rollback()
            message = "Счёт создан. Не удалось сохранить его на устройстве."
        }
    }

    private func flush(_ selected: LedgerScope, session: MobileSession, context: ModelContext) async throws -> Bool {
        let key = selected.key
        let pending = DeliveryStatus.local.rawValue
        let query = FetchDescriptor<QueuedLedgerOperation>(
            predicate: #Predicate { $0.scopeKey == key && $0.delivery == pending },
            sortBy: [SortDescriptor(\.queuedAt)])
        var delivered = false
        for operation in try context.fetch(query) {
            try Task.checkCancellation()
            guard session.ledgerScope == selected else { throw CancellationError() }
            let outcome: DeliveryStatus
            do {
                let request = operation.request
                let response = try await session.ledgerRequest(selected, resource: request.resource, body: request.body)
                guard try JSONDecoder().decode(Receipt.self, from: response).id == operation.commandID else {
                    throw SessionError.invalidResponse
                }
                outcome = .server
            } catch SessionError.rejected(let status) where [400, 403, 404, 409, 422].contains(status) {
                outcome = .conflict
            }
            operation.delivery = outcome.rawValue
            try context.save()
            try publish(selected, context: context)
            if scope == selected, outcome == .server { budgetChanges += 1 }
            delivered = delivered || outcome == .server
        }
        return delivered
    }

    private func loadAccounts(_ selected: LedgerScope, revision: Int, session: MobileSession, context: ModelContext) async throws {
        let payload = try await session.ledgerRequest(selected, resource: "accounts")
        let snapshot = try JSONDecoder().decode(AccountList.self, from: payload)
        try Task.checkCancellation()
        guard scope == selected, accountsRevision == revision else { return }
        try saveSnapshot(payload, key: selected.key, context: context)
        accounts = snapshot.accounts
        hasLoadedAccounts = true
    }

    private func saveSnapshot(_ payload: Data, key: String, context: ModelContext) throws {
        if let existing = try context.fetch(snapshots(for: key)).first {
            existing.payload = payload
        } else {
            context.insert(LedgerAccountSnapshot(scopeKey: key, payload: payload))
        }
        try context.save()
    }

    private func snapshots(for key: String) -> FetchDescriptor<LedgerAccountSnapshot> {
        return FetchDescriptor(predicate: #Predicate { $0.scopeKey == key })
    }

    private func publish(_ selected: LedgerScope, context: ModelContext) throws {
        let key = selected.key
        let query = FetchDescriptor<QueuedLedgerOperation>(
            predicate: #Predicate { $0.scopeKey == key }, sortBy: [SortDescriptor(\.queuedAt, order: .reverse)])
        guard scope == selected else { return }
        operations = try context.fetch(query)
    }
}
