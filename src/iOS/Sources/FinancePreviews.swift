#if DEBUG
import SwiftUI

private let overview = PersonalOverview(
    balanceKopecks: 100100, availableToAllocateKopecks: 80000,
    accountCount: 1, monthIncomeKopecks: 125000, monthExpenseKopecks: 24900,
    operations: []
)

#Preview("Главная · светлая") {
    FinanceShell(appearance: .constant(.light), previewOverview: overview)
        .preferredColorScheme(.light)
}

#Preview("Главная · тёмная") {
    FinanceShell(appearance: .constant(.dark), previewOverview: overview)
        .preferredColorScheme(.dark)
}
#endif
