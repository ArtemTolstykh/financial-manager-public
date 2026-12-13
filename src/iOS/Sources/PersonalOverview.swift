import Foundation
import Observation

@MainActor
@Observable
final class OverviewStore {
    enum State {
        case idle, loading, loaded(PersonalOverview), failed
    }

    private var scope: LedgerScope?
    private var state: State
    private var request = UUID()

    init(state: State = .idle) {
        self.state = state
    }

    func state(for selected: LedgerScope?) -> State {
        scope == selected ? state : .idle
    }

    func load(_ selected: LedgerScope, session: MobileSession) async {
        guard !Task.isCancelled, session.ledgerScope == selected else { return }
        let current = UUID()
        request = current
        state = .loading
        scope = selected
        do {
            let data = try await session.ledgerRequest(selected, resource: "overview")
            let overview = try JSONDecoder().decode(PersonalOverview.self, from: data)
            guard !Task.isCancelled, current == request, session.ledgerScope == selected else { return }
            state = .loaded(overview)
        } catch {
            guard !Task.isCancelled, current == request, session.ledgerScope == selected else { return }
            state = .failed
        }
    }
}

struct PersonalOverview: Decodable {
    let balanceKopecks: Decimal
    let availableToAllocateKopecks: Decimal?
    let accountCount: Int
    let monthIncomeKopecks: Decimal
    let monthExpenseKopecks: Decimal
    let operations: [JournalOperation]
}

struct JournalPage: Decodable {
    let operations: [JournalOperation]
    let nextCursor: String?
}

struct JournalOperation: Decodable, Identifiable {
    struct Posting: Decodable {
        let accountId: UUID?
        let amountKopecks: Int64
    }

    let id: UUID
    let kind: String
    let bookedOn: String
    let amountKopecks: Int64
    let postings: [Posting]
    var familyMovement: String? = nil

    var description: String {
        switch kind {
        case "opening": "Начальный остаток"
        case "income": "Доход"
        case "expense": "Расход"
        case "transfer": "Перевод между счетами"
        case "adjustment": "Корректировка остатка"
        case "reversal": "Отмена операции"
        case "family-movement": familyMovement == "purchase_refund" ? "Возврат покупки" : "Движение средств"
        default: "Операция"
        }
    }

    var accountAmount: Int64? {
        let entries = postings.filter { $0.accountId != nil }
        return entries.count == 1 ? entries.first?.amountKopecks : nil
    }
}
