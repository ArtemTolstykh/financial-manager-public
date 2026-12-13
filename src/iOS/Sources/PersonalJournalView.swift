import SwiftUI

struct PersonalJournalView: View {
    let session: MobileSession
    let scope: LedgerScope
    @State private var operations: [JournalOperation] = []
    @State private var nextCursor: String?
    @State private var loaded = false
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: FinanceLayout.itemSpacing) {
            if loaded {
                JournalList(title: "Проведённые операции", operations: operations)
            }
            if failed {
                Button("Повторить загрузку операций") { attempt += 1 }
                    .buttonStyle(.bordered)
            } else if nextCursor != nil {
                Button("Показать ещё") { attempt += 1 }
                    .buttonStyle(.bordered)
            } else if !loaded {
                ProgressView("Загружаем операции")
            }
        }
        .task(id: attempt) { await load() }
    }

    private func load() async {
        let query = nextCursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? []
        do {
            let data = try await session.ledgerRequest(scope, resource: "operations", query: query)
            let page = try JSONDecoder().decode(JournalPage.self, from: data)
            guard !Task.isCancelled, session.ledgerScope == scope else { return }
            operations.append(contentsOf: page.operations)
            nextCursor = page.nextCursor
            loaded = true
            failed = false
        } catch {
            if !Task.isCancelled, session.ledgerScope == scope { failed = true }
        }
    }
}
