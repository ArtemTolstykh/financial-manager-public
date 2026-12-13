import SwiftUI

struct ReceiptMailStatus: View {
    let session: MobileSession
    let scope: LedgerScope
    @State private var status: Status?
    @State private var requested = false
    @State private var message: String?

    private struct Status: Decodable {
        let folder: String
        let running: Bool
        let error: String?
        let updatedAt: String?
        let imported: Int
        let matched: Int
        let review: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let status {
                Section("Почта · \(status.folder)") {
                    if status.running || requested {
                        ProgressView("Получаем чеки")
                    } else {
                        Button("Синхронизировать почту") {
                            Task { await synchronize() }
                        }
                        .accessibilityIdentifier("receipt-mail-sync")
                    }
                    HStack {
                        Text("Новые чеки")
                        Spacer()
                        Text(String(status.imported)).accessibilityIdentifier("receipt-mail-imported-value")
                    }
                    LabeledContent("Уже есть в приложении", value: String(status.matched))
                    if status.review > 0 { LabeledContent("Писем на проверку", value: String(status.review)) }
                    if let message { Text(message).font(.footnote) }
                }
            }
        }
        .task(id: scope) { await fetchStatus() }
    }

    private func fetchStatus() async {
        do {
            let data = try await session.ledgerRequest(scope, resource: "receipts/mail")
            let next = try JSONDecoder().decode(Status.self, from: data)
            status = next
            message = switch next.error {
            case "authentication": "Сервер не смог войти в почту. Проверьте пароль приложения."
            case "folder_not_found": "Папка не найдена в Яндекс Почте."
            case nil: nil
            default: "Часть писем могла остаться в очереди. Повторите синхронизацию."
            }
        } catch { }
    }

    private func synchronize() async {
        guard !requested else { return }
        requested = true
        defer { requested = false }
        let previous = status?.updatedAt
        do {
            _ = try await session.ledgerRequest(scope, resource: "receipts/mail/sync", body: Data("{}".utf8))
            for _ in 0..<90 {
                try await Task.sleep(for: .seconds(2))
                await fetchStatus()
                if let status, !status.running && (status.updatedAt != previous || status.error != nil) { return }
            }
        } catch { message = FamilyFormat.error(error) }
    }
}
