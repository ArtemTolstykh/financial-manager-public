import Foundation
import SwiftUI

struct FinanceOverview: View {
    @Environment(\.colorScheme) private var scheme
    let overview: PersonalOverview?
    let syncDelayed: Bool
    let hasLocalChanges: Bool
    @Binding var preferences: HomePreferences
    let openReceipts: (() -> Void)?
    let scan: () -> Void
    let expense: () -> Void
    let createAccount: () -> Void
    let showOperations: () -> Void
    let openOperation: ((JournalOperation) -> Void)?
    let retry: () -> Void

    var body: some View {
        let colors = FinanceColors(scheme)
        VStack(alignment: .leading, spacing: FinanceLayout.blockSpacing) {
            if let overview {
                if overview.accountCount == 0 {
                    FinanceCard {
                        VStack(alignment: .leading, spacing: FinanceLayout.itemSpacing) {
                            FinanceMessage(title: "Добавьте первый счёт", icon: "wallet.bifold",
                                           detail: "Укажите, сколько денег на карте или наличными.")
                            Button("Создать счёт", action: createAccount)
                                .buttonStyle(.borderedProminent)
                                .frame(minHeight: FinanceLayout.minimumTap)
                                .accessibilityIdentifier("overview-create-account")
                        }
                    }
                } else {
                    BalanceCard(metric: preferences.metric, amount: preferences.metric.amount(in: overview),
                                hidesAmounts: $preferences.hidesAmounts)
                }
                if syncDelayed || hasLocalChanges {
                    Text(hasLocalChanges ? "Есть изменения на устройстве. Бюджеты и итоги месяца обновятся после синхронизации." :
                            "Показаны данные последней синхронизации.")
                        .font(.footnote)
                        .foregroundStyle(colors.secondary)
                }
            } else if syncDelayed {
                FinanceCard {
                    VStack(alignment: .leading, spacing: FinanceLayout.itemSpacing) {
                        FinanceMessage(title: "Сводка пока недоступна", icon: "wifi.slash",
                                       detail: "Первую сводку загрузим при подключении к сети.", isError: true)
                        Button("Повторить", action: retry)
                            .buttonStyle(.bordered)
                            .frame(minHeight: FinanceLayout.minimumTap)
                    }
                }
            } else {
                FinanceCard {
                    ProgressView("Загружаем сводку")
                        .tint(colors.accent)
                }
            }
            quickActions
            ForEach(preferences.order.filter { !preferences.hidden.contains($0) }) { widget in
                widgetView(widget)
            }
        }
    }

    @ViewBuilder private func widgetView(_ widget: HomeWidget) -> some View {
        if widget == .receipts {
            if let openReceipts {
                Button(widget.title, systemImage: "list.bullet.rectangle", action: openReceipts)
                    .frame(minHeight: FinanceLayout.minimumTap)
                    .accessibilityIdentifier("receipt-inbox")
            }
        } else if let overview, overview.accountCount > 0 {
            switch widget {
            case .month:
                FinanceCard {
                    VStack(alignment: .leading, spacing: FinanceLayout.itemSpacing) {
                        Text(widget.title).font(.headline).accessibilityAddTraits(.isHeader)
                        LabeledContent("Доходы") {
                            homeAmount(overview.monthIncomeKopecks).monospacedDigit()
                                .accessibilityIdentifier("overview-month-income")
                        }
                        LabeledContent("Расходы") {
                            homeAmount(overview.monthExpenseKopecks).monospacedDigit()
                                .accessibilityIdentifier("overview-month-expense")
                        }
                    }
                }
            case .recent:
                JournalList(title: widget.title, operations: overview.operations, showMore: showOperations,
                            hidesAmounts: preferences.hidesAmounts, openOperation: openOperation)
            case .receipts: EmptyView()
            }
        }
    }

    private func homeAmount(_ amount: Decimal) -> some View {
        Text(preferences.hidesAmounts ? "••••" : RubleAmount.label(amount))
            .accessibilityLabel(preferences.hidesAmounts ? "Сумма скрыта" : RubleAmount.label(amount))
    }

    private var quickActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FinanceLayout.itemSpacing) {
                quickAction("Сканировать чек", icon: "qrcode.viewfinder", action: scan, wraps: false)
                quickAction("Расход", icon: "arrow.up.right", action: expense, wraps: false)
            }
            VStack(spacing: FinanceLayout.itemSpacing) {
                quickAction("Сканировать чек", icon: "qrcode.viewfinder", action: scan, wraps: true)
                quickAction("Расход", icon: "arrow.up.right", action: expense, wraps: true)
            }
        }
    }

    private func quickAction(_ title: String, icon: String, action: @escaping () -> Void, wraps: Bool) -> some View {
        let colors = FinanceColors(scheme)
        return Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: !wraps, vertical: true)
                .padding(.horizontal, FinanceLayout.itemSpacing)
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(colors.accent)
                .background(colors.accentSurface, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }

}

struct JournalList: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let operations: [JournalOperation]
    var showMore: (() -> Void)?
    var hidesAmounts = false
    var openOperation: ((JournalOperation) -> Void)?

    var body: some View {
        let colors = FinanceColors(scheme)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.headline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let showMore, !operations.isEmpty {
                    Button("Все", action: showMore)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(colors.accent)
                        .frame(minWidth: FinanceLayout.minimumTap, minHeight: FinanceLayout.minimumTap)
                }
            }
            FinanceCard {
                if operations.isEmpty {
                    FinanceMessage(title: "Операций пока нет", icon: "list.bullet.rectangle",
                                   detail: "Когда появятся операции, они будут здесь.")
                } else {
                    VStack(spacing: 0) {
                        ForEach(operations) { operation in
                            if operation.id != operations.first?.id {
                                Rectangle().fill(colors.border).frame(height: 1)
                            }
                            if let openOperation {
                                let row = OperationRow(operation: operation, hidesAmounts: hidesAmounts, opensDetails: true)
                                Button { openOperation(operation) } label: {
                                    row.contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(row.accessibleLabel)
                                .accessibilityIdentifier("journal-operation-\(operation.id.uuidString.lowercased())")
                            } else {
                                OperationRow(operation: operation, hidesAmounts: hidesAmounts)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct BalanceCard: View {
    @Environment(\.colorScheme) private var scheme
    let metric: HomeMetric
    let amount: Decimal?
    @Binding var hidesAmounts: Bool

    var body: some View {
        let colors = FinanceColors(scheme)
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center) {
                Text(metric.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(colors.heroSecondary)
                    .accessibilityIdentifier("overview-metric")
                Spacer(minLength: 4)
                Button {
                    hidesAmounts.toggle()
                } label: {
                    Image(systemName: hidesAmounts ? "eye.slash" : "eye")
                        .frame(width: FinanceLayout.minimumTap, height: FinanceLayout.minimumTap)
                        .background(colors.onHero.opacity(0.13), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(hidesAmounts ? "Показать суммы" : "Скрыть суммы")
                .accessibilityIdentifier("overview-toggle-amounts")
            }
            let label = amount.map(RubleAmount.label) ?? "Недоступно"
            Text(hidesAmounts ? "••••" : label)
                .font(.system(.largeTitle, design: .rounded).weight(.bold))
                .monospacedDigit()
                .accessibilityLabel(hidesAmounts ? "Сумма скрыта" : label)
                .accessibilityIdentifier("overview-balance")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .foregroundStyle(colors.onHero)
        .background(colors.hero, in: RoundedRectangle(cornerRadius: FinanceLayout.cardRadius))
    }
}

private struct OperationRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    let operation: JournalOperation
    let hidesAmounts: Bool
    var opensDetails = false

    private var amountText: String {
        let amount = RubleAmount.label(Decimal(operation.accountAmount ?? operation.amountKopecks))
        return (operation.accountAmount ?? 0) > 0 ? "+" + amount : amount
    }

    var accessibleLabel: String {
        "\(operation.description), \(operation.bookedOn), \(hidesAmounts ? "Сумма скрыта" : amountText)"
    }

    var body: some View {
        let colors = FinanceColors(scheme)
        let accountAmount = operation.accountAmount
        let incoming = (accountAmount ?? 0) > 0
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))

        layout {
            HStack(alignment: .center, spacing: FinanceLayout.itemSpacing) {
                Image(systemName: accountAmount == nil ? "arrow.left.arrow.right" : incoming ? "arrow.down.left" : "arrow.up.right")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .foregroundStyle(incoming ? colors.success : colors.secondary)
                    .background(incoming ? colors.accentSurface : colors.background, in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(operation.description).font(.subheadline.weight(.semibold))
                    Text(operation.bookedOn).font(.caption).foregroundStyle(colors.secondary)
                    if operation.isReversed == true {
                        Text("Отменена").font(.caption).foregroundStyle(colors.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(hidesAmounts ? "••••" : amountText)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(incoming ? colors.success : colors.text)
                .fixedSize()
            if opensDetails {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(colors.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibleLabel)
        .accessibilityIdentifier("journal-operation-\(operation.id.uuidString.lowercased())")
    }
}
