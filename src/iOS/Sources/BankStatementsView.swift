import SwiftUI
import UniformTypeIdentifiers

private struct BankStatementIndex: Decodable, Identifiable {
    let id: UUID
    let accountName: String
    let rowCount: Int
    let pending: Int
}

private struct BankStatementDetail: Decodable {
    struct Row: Decodable, Identifiable {
        struct Match: Decodable, Identifiable {
            let id: UUID
            let bookedOn: String
            let kind: String
        }
        struct Other: Decodable, Identifiable {
            let id: UUID
            let accountName: String
            let occurred: String
        }
        let id: UUID
        let occurred: String
        let posted: String
        let kopecks: Int64
        let kind: String
        let decision: BankRowDecision?
        let matches: [Match]
        let transferMatches: [Other]
        let overlap: Bool

        var title: String {
            switch kind {
            case "internal_transfer": "Внутренний перевод"
            case "purchase": "Покупка"
            default: "Нужно определить вид операции"
            }
        }
    }

    let openedOn: String
    let creditsKopecks: Decimal
    let debitsKopecks: Decimal
    let rows: [Row]
}

private struct BankRowDecision: Codable {
    let rowId: UUID
    let action: String
    var operationId: UUID?
    var counterRowId: UUID?
    var separate = false
}

struct BankStatementsView: View {
    private struct Upload: Decodable { let id: UUID; let replay: Bool }
    let session: MobileSession
    let scope: LedgerScope
    let close: () -> Void
    @State private var records: [BankStatementIndex] = []
    @State private var accounts: [FamilyAccount] = []
    @State private var account: UUID?
    @State private var chooseFile = false
    @State private var uploading = false
    @State private var path: [UUID] = []
    @State private var message: String?

    private var endpoint: String { "spaces/\(scope.spaceID.uuidString)/bank-statements" }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section("Т‑Банк") {
                    Picker("Счёт выписки", selection: $account) {
                        Text("Выберите счёт").tag(nil as UUID?)
                        ForEach(accounts) { Text($0.name).tag(Optional($0.id)) }
                    }
                    Button("Выбрать PDF") { chooseFile = true }
                        .disabled(account == nil || uploading)
                        .accessibilityIdentifier("bank-pick-pdf")
                    if uploading { ProgressView("Сверяем итоги выписки") }
                    if let message { Text(message).font(.footnote) }
                }
                Section("Импортированные выписки") {
                    ForEach(records) { record in
                        NavigationLink(value: record.id) {
                            LabeledContent(record.accountName, value: "Проверить: \(record.pending) из \(record.rowCount)")
                        }
                        .accessibilityIdentifier("bank-statement-\(record.id.uuidString)")
                    }
                }
            }
            .navigationTitle("Выписки банка")
            .navigationDestination(for: UUID.self) { id in
                BankStatementReview(session: session, endpoint: endpoint, id: id)
            }
            .toolbar { Button("Закрыть", action: close) }
            .task { await load() }
            .onChange(of: path.isEmpty) { _, empty in
                if empty { Task { await load() } }
            }
            .refreshable { await load() }
        }
        .fileImporter(isPresented: $chooseFile, allowedContentTypes: [.pdf]) { result in
            guard let account else { return }
            Task { await upload(result, account: account) }
        }
    }

    private func load() async {
        do {
            let available: FamilyAccounts = try await session.familyRead("spaces/\(scope.spaceID.uuidString)/accounts")
            accounts = available.accounts
            if accounts.count == 1, account == nil { account = accounts.first?.id }
            records = try await session.familyRead(endpoint)
        } catch { message = FamilyFormat.error(error) }
    }

    private func upload(_ result: Result<URL, Error>, account: UUID) async {
        uploading = true
        message = nil
        defer { uploading = false }
        do {
            let url = try result.get()
            let bytes = try await Task.detached(priority: .userInitiated) { try Self.readPDF(url) }.value
            let data = try await session.authorizedRequest(path: "/api/v1/" + endpoint, body: bytes,
                query: [URLQueryItem(name: "accountId", value: account.uuidString)], contentType: "application/pdf")
            let entry = try JSONDecoder().decode(Upload.self, from: data)
            await load()
            if entry.replay { message = "Такая выписка уже есть у этого счёта." }
            path.append(entry.id)
        } catch SessionError.rejected(413) {
            message = "Файл превышает 10 МиБ."
        } catch SessionError.rejected(422) {
            message = "Формат выписки не поддерживается или суммы строк не сошлись с итогами."
        } catch SessionError.rejected(429) {
            message = "Сервер разбирает другую выписку. Повторите чуть позже."
        } catch { message = FamilyFormat.error(error) }
    }

    nonisolated private static func readPDF(_ url: URL) throws -> Data {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 10 * 1024 * 1024
        var bytes = Data()
        while let block = try file.read(upToCount: 65536), !block.isEmpty {
            guard bytes.count + block.count <= limit else { throw SessionError.rejected(413) }
            bytes.append(block)
        }
        return bytes
    }
}

private struct BankStatementReview: View {
    private struct Confirmation: Encodable { let rows: [BankRowDecision] }
    let session: MobileSession
    let endpoint: String
    let id: UUID
    @State private var detail: BankStatementDetail?
    @State private var selected: BankStatementDetail.Row?
    @State private var message: String?

    private var path: String { endpoint + "/" + id.uuidString }
    private var ready: [BankStatementDetail.Row] {
        guard let detail else { return [] }
        return Array(detail.rows.filter {
            $0.decision == nil && $0.kind == "purchase" && $0.matches.isEmpty && !$0.overlap &&
            String($0.occurred.prefix(10)) >= detail.openedOn
        }.prefix(100))
    }

    var body: some View {
        List {
            if let message { Text(message).font(.footnote) }
            if let detail {
                Section("Итоги сверены с PDF") {
                    LabeledContent("Пополнения", value: RubleAmount.label(detail.creditsKopecks))
                    LabeledContent("Списания", value: RubleAmount.label(detail.debitsKopecks))
                    if !ready.isEmpty {
                        FamilySubmit(title: "Учесть покупки без совпадений (\(ready.count))") {
                            try await save(ready.map { BankRowDecision(rowId: $0.id, action: "post") })
                        }
                    }
                }
                Section("Операции") {
                    ForEach(detail.rows) { row in
                        Button {
                            selected = row
                        } label: {
                            LabeledContent {
                                Text(RubleAmount.label(Decimal(row.kopecks)))
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(row.title)
                                    Text(date(row.occurred)).font(.caption)
                                    Text(status(row)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(row.decision != nil)
                    }
                }
            } else if message == nil {
                ProgressView()
            }
        }
        .navigationTitle("Сверка выписки")
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $selected) { row in
            NavigationStack {
                Form {
                    LabeledContent(row.title, value: RubleAmount.label(Decimal(row.kopecks)))
                    LabeledContent("Операция", value: date(row.occurred))
                    LabeledContent("Проведено банком", value: date(row.posted))
                    if row.overlap { Text("Похожая строка есть в другой выписке. Проверьте, отдельная ли это операция.") }
                    if !row.matches.isEmpty {
                        Section("Связать с записью в журнале") {
                            ForEach(row.matches) { match in
                                FamilySubmit(title: "\(match.bookedOn) · \(operationName(match.kind)) · \(match.id.uuidString.prefix(6))") {
                                    try await save([BankRowDecision(rowId: row.id, action: "link", operationId: match.id)])
                                }
                            }
                        }
                    }
                    if row.kind == "internal_transfer" {
                        Section("Встречная строка перевода") {
                            if row.transferMatches.isEmpty { Text("Загрузите выписку второго счёта или свяжите перевод с журналом.") }
                            ForEach(row.transferMatches) { other in
                                FamilySubmit(title: "\(other.accountName) · \(date(other.occurred))") {
                                    try await save([BankRowDecision(rowId: row.id, action: "transfer", counterRowId: other.id)])
                                }
                            }
                        }
                    } else if String(row.occurred.prefix(10)) >= (detail?.openedOn ?? "") {
                        FamilySubmit(title: row.kopecks < 0 ? "Учесть как отдельный расход" : "Учесть как отдельный доход") {
                            try await save([BankRowDecision(rowId: row.id, action: "post",
                                separate: row.overlap || !row.matches.isEmpty)])
                        }
                    }
                    FamilySubmit(title: "Пропустить строку") {
                        try await save([BankRowDecision(rowId: row.id, action: "skip")])
                    }
                }
                .navigationTitle("Строка выписки")
                .toolbar { Button("Закрыть") { selected = nil } }
            }
        }
    }

    private func load() async {
        do { detail = try await session.familyRead(path); message = nil }
        catch { message = FamilyFormat.error(error) }
    }

    private func save(_ rows: [BankRowDecision]) async throws {
        try await session.familyPost(path + "/confirm", Confirmation(rows: rows))
        selected = nil
        await load()
    }

    private func date(_ value: String) -> String { value.replacingOccurrences(of: "T", with: " ") }

    private func status(_ row: BankStatementDetail.Row) -> String {
        if row.decision?.action == "skip" { return "Пропущено" }
        if row.decision != nil { return "Учтено" }
        if !row.matches.isEmpty || row.overlap { return "Проверьте совпадение" }
        return "На проверку"
    }

    private func operationName(_ kind: String) -> String {
        switch kind {
        case "income": "Доход"
        case "expense": "Расход"
        case "transfer", "family-movement": "Перевод"
        default: "Корректировка"
        }
    }
}
