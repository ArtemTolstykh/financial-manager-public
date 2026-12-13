import Foundation

struct IncomeRule: Codable, Equatable, Identifiable {
    let budgetId: UUID
    let basisPoints: Int
    var id: UUID { budgetId }
}

struct IncomeVersion: Codable, Identifiable {
    let id: UUID
    let itemId: UUID
    let version: Int
    let kind: String
    let name: String
    let defaultTemplateId: UUID?
    let rules: [IncomeRule]?
}

struct IncomeSelection: Codable {
    let sourceId: UUID?
    let templateId: UUID?
    let version: Int?
    let rules: [IncomeRule]
    let coverFirst: Bool
}

struct IncomeShare: Codable, Identifiable {
    let budgetId: UUID
    let amountKopecks: Int64
    var id: UUID { budgetId }
}

struct ReversalImpact: Codable, Identifiable {
    let budgetId: UUID
    let beforeKopecks: Decimal
    let afterKopecks: Decimal
    var id: UUID { budgetId }
}

struct IncomePlan: Codable {
    let selection: IncomeSelection
    let gapKopecks: Decimal
    let heldKopecks: Int64
    let coverage: [IncomeShare]
    let shares: [IncomeShare]
    let unallocatedKopecks: Int64

    var freeRemainder: Int64 {
        let heldInPool = heldKopecks - coverage.reduce(Int64.zero) { $0 + $1.amountKopecks }
        return unallocatedKopecks - heldInPool
    }

    static func calculate(_ amount: Int64, selection: IncomeSelection, overview: BudgetOverviewResponse) -> IncomePlan {
        let reserved = overview.budgets.reduce(Decimal.zero) { $0 + max(0, $1.balanceKopecks) }
        let gap = selection.rules.isEmpty ? 0 : max(0, reserved - overview.allocatableCapital)
        let held = selection.coverFirst ? NSDecimalNumber(decimal: min(Decimal(amount), gap)).int64Value : 0
        var remaining = held
        var coverage = [IncomeShare]()
        for budget in overview.budgets.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard remaining > 0 else { break }
            if budget.deficitKopecks > 0 {
                let part = NSDecimalNumber(decimal: min(Decimal(remaining), budget.deficitKopecks)).int64Value
                coverage.append(IncomeShare(budgetId: budget.id, amountKopecks: part))
                remaining -= part
            }
        }
        let shares = split(amount - held, rules: selection.rules)
        let total = (shares + coverage).reduce(Int64.zero) { $0 + $1.amountKopecks }
        return IncomePlan(selection: selection, gapKopecks: gap, heldKopecks: held, coverage: coverage,
                          shares: shares, unallocatedKopecks: amount - total)
    }

    func exceedsFunds(amount: Int64, overview: BudgetOverviewResponse) -> Bool {
        if selection.coverFirst || selection.rules.isEmpty { return false }
        var balances = Dictionary(uniqueKeysWithValues: overview.budgets.map { ($0.id, $0.balanceKopecks) })
        for share in shares { balances[share.budgetId, default: 0] += Decimal(share.amountKopecks) }
        return balances.values.reduce(Decimal.zero) { $0 + max(0, $1) } > overview.allocatableCapital + Decimal(amount)
    }

    private static func split(_ amount: Int64, rules: [IncomeRule]) -> [IncomeShare] {
        // Split before multiplying to keep the full Int64 range exact.
        let whole = amount / 10_000
        let tails = rules.map { (amount % 10_000) * Int64($0.basisPoints) }
        var amounts = rules.indices.map { whole * Int64(rules[$0].basisPoints) + tails[$0] / 10_000 }
        let fractions = tails.map { $0 % 10_000 }
        let extras = Int((fractions.reduce(0, +) + 5_000) / 10_000)
        let order = rules.indices.sorted { left, right in
            fractions[left] == fractions[right] ? left < right : fractions[left] > fractions[right]
        }
        for index in order.prefix(extras) { amounts[index] += 1 }
        return rules.indices.map { IncomeShare(budgetId: rules[$0].budgetId, amountKopecks: amounts[$0]) }
    }
}
