import SwiftUI

struct IncomeDetails: View {
    let command: LedgerCommand
    let ledger: OfflineLedger
    let session: MobileSession
    let scope: LedgerScope
    @Environment(\.dismiss) private var dismiss
    @State private var impact: [ReversalImpact]?
    @State private var message: String?
    @State private var reason = ""
    @State private var loading = false

    private struct Reversal: Encodable {
        let id = UUID()
        let kind = "reversal"
        let bookedOn: String
        let reversesId: UUID
        let reason: String
        let reversalPreview: [ReversalImpact]
    }

    var body: some View {
        Form {
            if let plan = command.incomePlan {
                Section("Поступление \(command.bookedOn)") {
                    LabeledContent("Доход", value: RubleAmount.label(Decimal(command.amountKopecks)))
                    if let version = plan.selection.version {
                        LabeledContent("Версия сценария", value: String(version))
                    }
                    if plan.heldKopecks > 0 {
                        LabeledContent("На покрытие", value: RubleAmount.label(Decimal(plan.heldKopecks)))
                        ForEach(plan.coverage) { line in
                            LabeledContent(name(line.id), value: RubleAmount.label(Decimal(line.amountKopecks)))
                        }
                    }
                    ForEach(plan.shares) { line in
                        LabeledContent(name(line.id), value: RubleAmount.label(Decimal(line.amountKopecks)))
                    }
                    LabeledContent("Остаток после распределения", value: RubleAmount.label(Decimal(plan.freeRemainder)))
                }
            }
            if let reversal = ledger.operations.first(where: {
                $0.reversedID == command.id && $0.delivery != DeliveryStatus.conflict.rawValue
            }) {
                Text(reversal.delivery == DeliveryStatus.server.rawValue ? "Доход отменён" : "Отмена ожидает отправки")
            } else if let impact {
                Section("После отмены дохода") {
                    ForEach(impact) { line in
                        LabeledContent(name(line.id)) {
                            Text("\(RubleAmount.label(line.beforeKopecks)) → \(RubleAmount.label(line.afterKopecks))")
                        }
                    }
                    if impact.contains(where: { $0.afterKopecks < 0 }) {
                        Text("После отмены в бюджете останется дефицит.").foregroundStyle(.red)
                    }
                    TextField("Причина отмены", text: $reason)
                    Button("Подтвердить отмену", role: .destructive) {
                        let reversal = Reversal(bookedOn: IncomeForm.dateFormat.string(from: Date()),
                                                reversesId: command.id, reason: reason, reversalPreview: impact)
                        if ledger.enqueue(reversal, id: reversal.id, amount: command.amountKopecks,
                                          resource: "operations", title: "Отмена дохода", for: scope) { dismiss() }
                    }
                    .disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || reason.utf16.count > 240)
                }
            } else {
                Button("Посмотреть последствия отмены") {
                    loading = true
                    Task { await loadImpact() }
                }
                .disabled(loading)
            }
            if let message { Text(message) }
        }
        .navigationTitle("Распределение")
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
    }

    private func name(_ id: UUID) -> String {
        ledger.budgetCatalog?.sourceName(id) ?? id.uuidString
    }

    private func loadImpact() async {
        defer { loading = false }
        message = nil
        do {
            let resource = "income/\(command.id.uuidString)/reversal-preview"
            let response = try await session.ledgerRequest(scope, resource: resource)
            impact = try JSONDecoder().decode([ReversalImpact].self, from: response)
        } catch SessionError.rejected(409) {
            message = "Этот доход уже отменён."
        } catch {
            message = "Не удалось получить остатки. Проверьте соединение и повторите."
        }
    }
}
