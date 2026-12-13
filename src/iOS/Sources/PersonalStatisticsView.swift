import SwiftUI

struct PersonalStatisticsView: View {
    let session: MobileSession
    let scope: LedgerScope
    let revision: Int
    @State private var from = Calendar.current.dateInterval(of: .month, for: .now)?.start ?? .now
    @State private var to = Date.now
    @State private var report: Report?
    @State private var failed = false
    @State private var retry = 0

    private struct Report: Decodable {
        struct Category: Decodable, Identifiable {
            let name: String?
            let expenseKopecks: Decimal
            var id: String? { name }
        }

        let incomeKopecks: Decimal
        let expenseKopecks: Decimal
        let categories: [Category]
    }

    private struct Request: Hashable {
        let from: String
        let to: String
        let revision: Int
        let retry: Int
    }

    var body: some View {
        let format = IncomeForm.dateFormat
        let request = Request(from: format.string(from: from), to: format.string(from: to), revision: revision, retry: retry)
        VStack(alignment: .leading, spacing: FinanceLayout.blockSpacing) {
            FinanceCard {
                VStack(spacing: FinanceLayout.itemSpacing) {
                    DatePicker("С", selection: $from, in: ...to, displayedComponents: .date)
                        .accessibilityLabel("Начало периода")
                        .accessibilityIdentifier("statistics-from")
                    DatePicker("По", selection: $to, in: from...Date.now, displayedComponents: .date)
                        .accessibilityLabel("Конец периода")
                        .accessibilityIdentifier("statistics-to")
                }
            }
            if let report {
                FinanceCard {
                    VStack(alignment: .leading, spacing: FinanceLayout.itemSpacing) {
                        metric("Доходы", amount: report.incomeKopecks, id: "statistics-income")
                        metric("Расходы с учётом возвратов", amount: report.expenseKopecks, id: "statistics-expense")
                    }
                }
                FinanceCard {
                    VStack(alignment: .leading, spacing: FinanceLayout.itemSpacing) {
                        Text("Расходы по категориям").font(.headline).accessibilityAddTraits(.isHeader)
                        if report.categories.isEmpty { Text("Нет расходов за период").font(.subheadline) }
                        ForEach(report.categories) { category in
                            metric(category.name ?? "Без категории", amount: category.expenseKopecks,
                                   id: "statistics-category-\(category.name ?? "uncategorized")")
                        }
                    }
                }
            } else if failed {
                FinanceCard {
                    VStack(alignment: .leading, spacing: FinanceLayout.itemSpacing) {
                        FinanceMessage(title: "Отчёт недоступен", icon: "wifi.slash",
                                       detail: "Проверьте подключение и повторите.", isError: true)
                        Button("Повторить") { retry += 1 }
                            .buttonStyle(.bordered)
                            .frame(minHeight: FinanceLayout.minimumTap)
                    }
                }
            } else {
                ProgressView("Загружаем отчёт")
            }
        }
        .task(id: request) { await load(request) }
    }

    private func metric(_ title: String, amount: Decimal, id: String) -> some View {
        LabeledContent(title) {
            Text(RubleAmount.label(amount)).monospacedDigit().accessibilityIdentifier(id)
        }
    }

    private func load(_ request: Request) async {
        guard !Task.isCancelled else { return }
        report = nil
        failed = false
        do {
            let data = try await session.ledgerRequest(scope, resource: "statistics", query: [
                URLQueryItem(name: "from", value: request.from), URLQueryItem(name: "to", value: request.to)
            ])
            let loaded = try JSONDecoder().decode(Report.self, from: data)
            guard !Task.isCancelled, session.ledgerScope == scope else { return }
            report = loaded
        } catch {
            if !Task.isCancelled, session.ledgerScope == scope { failed = true }
        }
    }
}
