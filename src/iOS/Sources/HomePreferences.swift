import Foundation

enum HomeMetric: String, CaseIterable, Codable, Identifiable {
    case balance, available

    var id: String { rawValue }

    var title: String {
        switch self {
        case .balance: "Личный баланс"
        case .available: "Свободно для выделения"
        }
    }

    func amount(in overview: PersonalOverview) -> Decimal? {
        switch self {
        case .balance: overview.balanceKopecks
        case .available: overview.availableToAllocateKopecks
        }
    }
}

enum HomeWidget: String, CaseIterable, Codable, Identifiable {
    case receipts, month, recent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .receipts: "Чеки на проверку"
        case .month: "За этот месяц"
        case .recent: "Последние операции"
        }
    }
}

struct HomePreferences: Codable {
    var metric: HomeMetric = .balance
    var hidesAmounts = false
    var hidden: Set<HomeWidget> = []
    var order: [HomeWidget] = HomeWidget.allCases

    static func storageKey(for scope: LedgerScope) -> String {
        "personalHome.v1/\(scope.key)"
    }

    mutating func setVisible(_ visible: Bool, for widget: HomeWidget) {
        if visible { hidden.remove(widget) }
        else { hidden.insert(widget) }
    }

    mutating func move(_ widget: HomeWidget, by offset: Int) {
        guard let index = order.firstIndex(of: widget), order.indices.contains(index + offset) else { return }
        order.swapAt(index, index + offset)
    }
}
