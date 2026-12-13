import SwiftUI

struct FirstAccountForm: View {
    let session: MobileSession
    let scope: LedgerScope
    let saved: (LedgerAccountChoice) -> Void
    let cancel: () -> Void
    @State private var id = UUID()
    @State private var name = ""
    @State private var kind = "bank"
    @State private var amount = "0"
    @State private var opened = Date()

    private struct Account: Encodable {
        let id: UUID
        let name: String
        let kind: String
        let openedOn: String
        let openingKopecks: Int64
    }

    private var account: Account? {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = amount.trimmingCharacters(in: .whitespacesAndNewlines)
        let negative = value.hasPrefix("-")
        guard !label.isEmpty, label.utf16.count <= 120,
              let kopecks = RubleAmount.kopecks(negative ? String(value.dropFirst()) : value, allowsZero: true) else { return nil }
        return Account(id: id, name: label, kind: kind, openedOn: IncomeForm.dateFormat.string(from: opened),
                       openingKopecks: negative ? -kopecks : kopecks)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Название", text: $name)
                    .accessibilityIdentifier("first-account-name")
                Picker("Тип счёта", selection: $kind) {
                    Text("Банковский счёт").tag("bank")
                    Text("Наличные").tag("cash")
                    Text("Накопительный счёт").tag("savings")
                    Text("Вклад").tag("deposit")
                    Text("Другой").tag("custom")
                }
                TextField("Начальный остаток в ₽", text: $amount)
                    .keyboardType(.numbersAndPunctuation)
                DatePicker("На дату", selection: $opened, in: ...Date(), displayedComponents: .date)
                FamilySubmit(title: "Сохранить счёт", enabled: account != nil) {
                    guard let account else { return }
                    let data = try await session.ledgerRequest(scope, resource: "accounts", body: JSONEncoder().encode(account))
                    guard session.ledgerScope == scope else { return }
                    let created = try JSONDecoder().decode(LedgerAccountChoice.self, from: data)
                    guard created.id == account.id else { throw SessionError.invalidResponse }
                    saved(created)
                }
            }
            .navigationTitle("Первый счёт")
            .toolbar { Button("Закрыть", action: cancel) }
        }
    }
}
