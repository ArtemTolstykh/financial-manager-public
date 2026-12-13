import Foundation
struct PersonalOverview: Codable {
    var balanceKopecks: Decimal
    let availableToAllocateKopecks: Decimal?
    let accountCount: Int
    let monthIncomeKopecks: Decimal
    let monthExpenseKopecks: Decimal
    var operations: [JournalOperation]
}

struct JournalPage: Decodable {
    let operations: [JournalOperation]
    let nextCursor: String?
}

struct JournalOperation: Codable, Identifiable {
    struct Posting: Codable {
        let accountId: UUID?
        let amountKopecks: Int64
    }

    let id: UUID
    let kind: String
    let bookedOn: String
    let amountKopecks: Int64
    let postings: [Posting]
    var familyMovement: String? = nil
    var createdAt: String? = nil
    var reversesId: UUID? = nil
    var isReversed: Bool? = nil
    var incomePlan: IncomePlan? = nil
    var reason: String? = nil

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

    var balanceChange: Decimal {
        postings.reduce(0) { $0 + ($1.accountId == nil ? 0 : Decimal($1.amountKopecks)) }
    }

    private var creationDate: Date {
        guard let createdAt else { return .distantPast }
        return (try? Date(createdAt, strategy: .iso8601.time(includingFractionalSeconds: true))) ??
            (try? Date(createdAt, strategy: .iso8601)) ?? .distantPast
    }

    static func newestFirst(_ left: Self, _ right: Self) -> Bool {
        if left.bookedOn != right.bookedOn { return left.bookedOn > right.bookedOn }
        let leftTime = left.creationDate
        let rightTime = right.creationDate
        if leftTime != rightTime { return leftTime > rightTime }
        return left.id.uuidString > right.id.uuidString
    }
}
