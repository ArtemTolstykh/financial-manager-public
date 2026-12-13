import SwiftUI

struct ReceiptAllocation: Encodable {
    let row: Int
    var category: String?
    var budgetId: UUID?
}

struct ReceiptPaymentPicker: View {
    private struct Matches: Decodable {
        struct Candidate: Decodable, Identifiable {
            let id: UUID
            let createdAt: Date
        }
        let candidates: [Candidate]
        let requiresChoice: Bool
    }

    let session: MobileSession
    let scope: LedgerScope
    let receiptID: UUID
    let accountID: UUID?
    var familyID: UUID?
    @Binding var choice: String?
    @State private var matches: Matches?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let matches, matches.requiresChoice {
                Picker("Списание", selection: $choice) {
                    Text("Выберите списание").tag(nil as String?)
                    ForEach(matches.candidates) { entry in
                        let time = entry.createdAt.formatted(.dateTime.day().month().hour().minute().second())
                        Text("Запись от \(time) · \(entry.id.uuidString.prefix(6))").tag(Optional(entry.id.uuidString))
                    }
                    Text("Это отдельная покупка").tag(Optional("separate"))
                }
                .accessibilityIdentifier("receipt-payment-match")
                Text("Есть запись с такой же суммой, датой и счётом. Выберите её, если она относится к этому чеку.")
                    .font(.footnote)
            } else if failed {
                Button("Повторить поиск списания") { attempt += 1 }
            } else if accountID != nil && matches == nil {
                ProgressView("Проверяем журнал")
            }
        }
        .task(id: "\(familyID?.uuidString ?? "")/\(accountID?.uuidString ?? "")/\(attempt)") {
            await load()
        }
    }

    private func load() async {
        choice = nil
        matches = nil
        failed = false
        guard let accountID else { return }
        var query = [URLQueryItem(name: "accountId", value: accountID.uuidString)]
        if let familyID { query.append(URLQueryItem(name: "familyId", value: familyID.uuidString)) }
        do {
            let data = try await session.authorizedRequest(
                path: "/api/v1/spaces/\(scope.spaceID.uuidString)/receipts/\(receiptID.uuidString)/matches", query: query)
            try Task.checkCancellation()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                let raw = try decoder.singleValueContainer().decode(String.self)
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let time = formatter.date(from: raw) { return time }
                formatter.formatOptions = [.withInternetDateTime]
                guard let time = formatter.date(from: raw) else { throw SessionError.invalidResponse }
                return time
            }
            let result = try decoder.decode(Matches.self, from: data)
            matches = result
            if !result.requiresChoice { choice = "new" }
        } catch { if !Task.isCancelled { failed = true } }
    }
}

struct ReceiptProductHistory: View {
    private struct Entry: Decodable {
        let bookedOn: String
        let item: ReceiptDraft.Item
        let operationType: Int
        let reversed: Bool
    }
    let session: MobileSession
    let scope: LedgerScope
    let name: String
    @State private var entries: [Entry] = []
    @State private var message: String?

    var body: some View {
        List {
            if let message { Text(message) }
            ForEach(entries.indices, id: \.self) { index in
                let entry = entries[index]
                let status = entry.reversed ? "Отменено · " : entry.operationType == 2 ? "Возврат · " : ""
                LabeledContent("\(status)\(entry.bookedOn) · \(entry.item.quantity.formatted())",
                               value: RubleAmount.label(Decimal(entry.item.totalKopecks)))
            }
        }
        .navigationTitle(name)
        .task {
            do {
                let data = try await session.authorizedRequest(path: "/api/v1/spaces/\(scope.spaceID.uuidString)/receipts/products",
                    query: [URLQueryItem(name: "name", value: name)])
                entries = try JSONDecoder().decode([Entry].self, from: data)
                message = entries.isEmpty ? "Покупок пока нет." : nil
            } catch { message = FamilyFormat.error(error) }
        }
    }
}

struct ReceiptReturnControls: View {
    private struct Original: Decodable, Identifiable {
        let id: UUID
        let bookedOn: String
        let amountKopecks: Int64
    }

    let session: MobileSession
    let scope: LedgerScope
    let receiptID: UUID
    let done: () async -> Void
    @State private var choices: [Original] = []
    @State private var original: UUID?
    @State private var message: String?

    var body: some View {
        Section("Возврат") {
            if let message { Text(message).font(.footnote) }
            if !choices.isEmpty {
                Picker("Исходная покупка", selection: $original) {
                    Text("Выберите чек").tag(nil as UUID?)
                    ForEach(choices) { row in
                        Text("\(row.bookedOn) · \(RubleAmount.label(Decimal(row.amountKopecks))) · \(row.id.uuidString.prefix(6))")
                            .tag(Optional(row.id))
                    }
                }
                FamilySubmit(title: "Подтвердить возврат", enabled: original != nil) {
                    guard let original else { return }
                    _ = try await session.ledgerRequest(scope, resource: "receipts/\(receiptID.uuidString)/refunds",
                        body: JSONEncoder().encode(["originalId": original]))
                    await done()
                }
            }
        }
        .task {
            do {
                let result = try await session.ledgerRequest(scope, resource: "receipts/\(receiptID.uuidString)/refunds/originals")
                choices = try JSONDecoder().decode([Original].self, from: result)
                message = choices.isEmpty ? "Подходящий личный чек не найден. Семейный возврат можно записать в исходной покупке." : nil
            } catch { message = FamilyFormat.error(error) }
        }
    }
}
